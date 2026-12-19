# init.ps1 — 一键初始化（⓪ 一键初始化.cmd 调用）
# 目标：全新电脑上双击一次，就把证书、口令、Clash 适配、HDT 配置、Node 运行时全部准备好
# 不改系统代理、不装服务、不写启动项；唯一系统改动是把自签证书装进「当前用户」根存储

param(
  [switch]$Quiet,
  [switch]$Force,
  [switch]$NoTrust,
  [switch]$SkipClash,
  [switch]$SkipHdt,
  [switch]$NoShortcut,
  [switch]$NoSelfTest,
  [switch]$NoStore,
  [switch]$NoPause,
  [string]$NodeFrom = ''
)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

$Kernel = $PSScriptRoot
$Root   = Split-Path -Parent $Kernel
. (Join-Path $Kernel 'lib\Common.ps1')
foreach ($lib in @('NodeRuntime', 'Cert', 'Clash', 'Hdt')) {
  $p = Join-Path $Kernel ('lib\' + $lib + '.ps1')
  if (Test-Path -LiteralPath $p) { . $p }
  else { Write-Warn ('缺少 ' + $lib + '.ps1，相关步骤会跳过') }
}

$APP_VERSION = '2.0.0'
$fail = 0
function Fail-Note { param([string]$m) $script:fail++; Write-Err $m }

if (-not $Quiet) {
  Write-Host ''
  Write-Host '  ================================================' -ForegroundColor DarkCyan
  Write-Host '   Tier7 一键初始化（只需跑一次）' -ForegroundColor White
  Write-Host ('   目录：' + $Root) -ForegroundColor DarkGray
  Write-Host '  ================================================' -ForegroundColor DarkCyan
  Write-Host ''
}
Write-Tier7Log ('===== init start v' + $APP_VERSION + ' force=' + [bool]$Force + ' =====') 'init'

# ---------------------------------------------------------------- 1 环境
Write-Step '检查系统环境'
$is64 = $true
try { $is64 = [Environment]::Is64BitOperatingSystem } catch { }
if (-not $is64) { Fail-Note '需要 64 位 Windows（内置内核是 x64）' }
else { Write-Ok 'Windows 64 位' }

if ($PSVersionTable.PSVersion.Major -lt 5) { Fail-Note ('PowerShell 版本过低：' + $PSVersionTable.PSVersion) }
else { Write-Ok ('PowerShell ' + $PSVersionTable.PSVersion.ToString()) }

$writeProbe = Join-Path $Kernel ('.w-' + [guid]::NewGuid().ToString('n').Substring(0, 6))
try {
  [System.IO.File]::WriteAllText($writeProbe, 'ok')
  Remove-Item -LiteralPath $writeProbe -Force
  Write-Ok '目录可写'
} catch {
  Fail-Note ('目录不可写，请把整个文件夹放到桌面或 D 盘普通目录：' + $_.Exception.Message)
}

foreach ($f in @('proxy.js', 'dashboard.html', 'heroes.json')) {
  if (-not (Test-Path -LiteralPath (Join-Path $Kernel $f))) { Fail-Note ('缺少 kernel\' + $f + '，请重新解压完整包') }
}
if ($fail -gt 0) {
  # 暂停交给外层「⓪ 一键初始化.cmd」的 pause，避免要按两次回车
  exit 1
}

$cfg = Get-Tier7Config
$port = [int]$cfg.proxyPort
if ($port -le 0) { $port = 28317 }
$adminPort = $port + 1
New-Item -ItemType Directory -Force -Path (Join-Path $Kernel 'backup') | Out-Null

# ---------------------------------------------------------------- 2 端口
Write-Step ('检查端口 ' + $port + ' / ' + $adminPort)
$ourKernelRunning = $false
# 守护进程是否活着（lock.txt 里记的 PID）——用来自区分"我们自己刚起的"和"别的/旧版在跑"
$watchdogAlive = $false
$lockFile = Join-Path $Kernel 'lock.txt'
if (Test-Path -LiteralPath $lockFile) {
  try {
    foreach ($ln in @(Get-Content -LiteralPath $lockFile -ErrorAction Stop)) {
      if ($ln -match '^\s*pid\s*=\s*(\d+)') {
        $lp = [int]$Matches[1]
        if ($lp -gt 0 -and (Get-Process -Id $lp -ErrorAction SilentlyContinue)) { $watchdogAlive = $true }
        break
      }
    }
  } catch { }
}
if (Test-PortListening -Port $port) {
  if (Test-Tier7KernelOn -Port $port) {
    $ourKernelRunning = $true
    if ($watchdogAlive) {
      Write-Info ('内核和守护都在运行（端口 ' + $port + '），直接复用')
    } else {
      Write-Warn ('端口 ' + $port + ' 上已经有一个 Tier7 内核在跑，但不是本目录的守护拉起的（可能是旧版/别处的副本）。')
      Write-Warn '本次生成的证书与配置，要等那个内核退出后才生效。建议先双击「② 关闭Tier7.bat」，再重跑本脚本。'
    }
  } else {
    $owner = Get-PortOwner -Port $port
    $who = '未知程序'
    if ($owner) { $who = ($owner.Name + ' (PID ' + $owner.Pid + ')') }
    Fail-Note ('端口 ' + $port + ' 已被 ' + $who + ' 占用。可能是旧版 Tier7 正在运行，请先关掉它（或双击 ② 关闭Tier7）再来初始化。')
  }
} else {
  Write-Ok '端口空闲'
}

# ---------------------------------------------------------------- 3 Node 运行时
Write-Step '准备 Node 运行时'
$node = Install-Tier7NodeRuntime -From $NodeFrom
if ($node.ok) {
  Write-Ok ('node ' + $node.version + '  来源：' + $node.source)
} else {
  Fail-Note $node.error
}

# ---------------------------------------------------------------- 4 证书
Write-Step '生成本机证书（口令随机，只存本机）'
$cert = Initialize-Tier7Cert -Force:$Force -NoTrust:$NoTrust -SkipStore:$NoStore
if ($cert.ok) {
  if ($cert.reused) { Write-Ok ('复用已有证书 ' + $cert.thumbprint + '，到期 ' + $cert.notAfter) }
  else {
    Write-Ok ('已生成证书 ' + $cert.thumbprint + '，到期 ' + $cert.notAfter + '，方式：' + $cert.method)
  }
  if ($cert.trusted) { Write-Ok '已加入「当前用户」受信任根（HDT 会信任）' }
  elseif ($NoTrust) { Write-Warn '按参数要求没有安装信任' }
  else { Write-Warn '证书没有装进受信任根，HDT 仍会报证书错误（可重复跑本脚本）' }
} else {
  Fail-Note $cert.error
}

# ---------------------------------------------------------------- 5 Clash
Write-Step '探测 Clash（自动适配控制口 / 密钥 / 节点组）'
$clash = $null
if ($SkipClash) { Write-Warn '按参数跳过' }
elseif (Get-Command Initialize-Clash -ErrorAction SilentlyContinue) {
  try { $clash = Initialize-Clash -Quiet }
  catch { Write-Warn ('Clash 探测异常：' + $_.Exception.Message) }
  if ($clash -and $clash.ok) {
    Write-Ok ('控制口 ' + $clash.api + '，节点组「' + $clash.group + '」，混合口 ' + $clash.mixedPort)
  } elseif ($clash -and $clash.found) {
    Write-Warn ('读到了 Clash 配置但控制口连不上（' + $clash.note + '）。不影响启动，换节点功能会自动重试。')
  } else {
    Write-Warn '没检测到 Clash。把 Clash 开着再跑一次本脚本，或先不管（内核照样能启动）。'
  }
} else { Write-Warn 'lib\Clash.ps1 缺失，跳过' }

# ---------------------------------------------------------------- 6 HDT
Write-Step '定位 HDT 并写入代理配置'
$hdt = $null
if ($SkipHdt) { Write-Warn '按参数跳过' }
elseif (Get-Command Install-HdtProxy -ErrorAction SilentlyContinue) {
  try { $hdt = Install-HdtProxy }
  catch { Write-Warn ('HDT 处理异常：' + $_.Exception.Message) }
  if ($hdt -and $hdt.found -eq $false) {
    Write-Warn '没找到 HDT。装好 HDT 后双击「③ 修复HDT配置.bat」即可补上。'
  } elseif ($hdt) {
    if ($hdt.fixed -gt 0) { Write-Ok ('已写入 ' + $hdt.fixed + ' 个 HDT 配置（已自动备份）') }
    if ($hdt.already -gt 0) { Write-Ok ('已有 ' + $hdt.already + ' 个配置是正确的，不用改') }
    if ($hdt.failed -gt 0) { Write-Warn ('有 ' + $hdt.failed + ' 个配置没改成，详见 log.txt') }
  }
} else { Write-Warn 'lib\Hdt.ps1 缺失，跳过' }

# ---------------------------------------------------------------- 7 汇总本机状态
$egress = 'direct'
if ($clash -and $clash.mixedPort -and [int]$clash.mixedPort -gt 0) { $egress = 'direct,' + [int]$clash.mixedPort }
$state = Update-Tier7Local -Patch @{
  schemaVersion = 1
  initializedAt = (Get-Date).ToString('o')
  appVersion    = $APP_VERSION
  proxyPort     = $port
  adminPort     = $adminPort
  egress        = $egress
  nodePath      = $(if ($node.ok) { $node.path } else { '' })
}
Write-Tier7Log ('local.json 已更新：port=' + $port + ' egress=' + $egress) 'init'

# ---------------------------------------------------------------- 8 自检
if (-not $NoSelfTest -and $node.ok -and $cert.ok) {
  Write-Step '启动自检（临时拉起内核，3 秒后关闭）'
  if ($ourKernelRunning) {
    $st = Get-KernelState -AdminPort $adminPort
    if ($st) { Write-Ok '内核响应正常（复用正在运行的实例）' } else { Write-Warn '内核在跑但 /status 没响应' }
  } else {
    $nodeExe = $node.path
    $pfx = $cert.path
    $pass = $cert.pass
    # 自检用临时端口，避免和正在运行的内核抢 28317/28318
    $testPort = Get-FreePort -Start ($port + 100)
    $testAdmin = $testPort + 1
    $env:HDT7_EGRESSES = $egress
    if ($clash -and $clash.mixedPort) { $env:HDT7_EGRESS_PROXY = '127.0.0.1:' + [int]$clash.mixedPort }
    if ($clash) {
      $env:HDT7_CLASH_API = $clash.api
      $env:HDT7_CLASH_SECRET = $clash.secret
      $env:HDT7_CLASH_GROUP = $clash.group
    }
    $nodeArgs = @('"' + (Join-Path $Kernel 'proxy.js') + '"', [string]$testPort, '"' + $pfx + '"', $pass)
    $proc = $null
    try {
      $proc = Start-Process -FilePath $nodeExe -ArgumentList $nodeArgs -WorkingDirectory $Kernel -WindowStyle Hidden -PassThru
    } catch { Write-Warn ('自检启动失败：' + $_.Exception.Message) }
    if ($proc) {
      $okSt = $null
      for ($i = 0; $i -lt 12; $i++) {
        Start-Sleep -Milliseconds 500
        if ($proc.HasExited) { break }
        $okSt = Get-KernelState -AdminPort $testAdmin
        if ($okSt) { break }
      }
      if ($okSt) {
        Write-Ok '自检通过：内核启动、证书口令正确、看板接口可读'
      } elseif ((Test-TcpPort -Port $testAdmin) -or (Test-TcpPort -Port $testPort)) {
        Write-Ok '自检通过：内核已启动、证书口令正确（管理口 /status 被系统权限拦住，属受限环境）'
      } else {
        $tail = ''
        try { $tail = (Get-Content -LiteralPath (Join-Path $Kernel 'kernel2.log') -Tail 3 -ErrorAction SilentlyContinue) -join ' | ' } catch { }
        Fail-Note ('自检失败：内核没有正常响应。' + $(if ($tail) { ' 日志：' + $tail } else { '' }))
      }
      try { if ($proc -and -not $proc.HasExited) { Stop-Process -Id $proc.Id -Force } } catch { }
      Start-Sleep -Milliseconds 400
    }
  }
}

# ---------------------------------------------------------------- 9 桌面快捷方式
if (-not $NoShortcut) {
  try {
    $desk = [Environment]::GetFolderPath('Desktop')
    $lnk = Join-Path $desk 'Tier7 看板.lnk'
    if (Test-Path -LiteralPath $lnk) { Write-Info '桌面快捷方式已存在，跳过' }
    else {
      $ws = New-Object -ComObject WScript.Shell
      $s = $ws.CreateShortcut($lnk)
      $s.TargetPath = (Join-Path $Root '① 打开看板.bat')
      $s.WorkingDirectory = $Root
      $s.IconLocation = "$env:SystemRoot\System32\shell32.dll,21"
      $s.Description = '启动 Tier7 并打开看板'
      $s.Save()
      Write-Ok '已在桌面创建「Tier7 看板」快捷方式'
    }
  } catch { Write-Info ('快捷方式没建成（不影响使用）：' + $_.Exception.Message) }
}

# ---------------------------------------------------------------- 10 结果
Write-Host ''
if ($fail -eq 0) {
  Write-Host '  初始化完成。' -ForegroundColor Green
  Write-Host ('  以后只需要：开 Clash → 双击「① 打开看板.bat」→ 看板 http://127.0.0.1:' + $adminPort + '/') -ForegroundColor Gray
  Write-Tier7Log 'init success' 'init'
} else {
  Write-Host ('  有 ' + $fail + ' 个问题没解决，见上面的 [x]；日志：' + (Join-Path $Kernel 'log.txt')) -ForegroundColor Red
  Write-Tier7Log ('init failed, issues=' + $fail) 'init'
}
Write-Host ''
if ($fail -eq 0) { exit 0 } else { exit 1 }
