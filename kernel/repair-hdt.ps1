<#
  kernel\repair-hdt.ps1 —— ③ 修复 HDT 配置
  ---------------------------------------------------------------------------
  把 HDT 的 config.xml 里的 <system.net> 指到本机内核（127.0.0.1:<proxyPort>），
  端口取自 kernel\local.json，不写死。改前改后都用 [xml] 校验，并留备份。
  真正的实现由 lib\Hdt.ps1 提供（Install-HdtProxy / Get-HdtStatus）。

  用法：
    powershell -NoProfile -ExecutionPolicy Bypass -File kernel\repair-hdt.ps1
    powershell ... -File kernel\repair-hdt.ps1 -NoPause   # 给 bat 用（bat 自己 pause）
    powershell ... -File kernel\repair-hdt.ps1 -Force     # 即使已经是我们的配置也重写

  退出码：
    0  修好了 / 本来就是对的 / 没装 HDT（只提示，不算失败）
    1  失败（缺 lib\Hdt.ps1、写不进去、XML 校验不过等）
#>
param(
  [switch]$NoPause,
  [switch]$Force
)

$KernelDir = $PSScriptRoot
$CommonPath = Join-Path $KernelDir 'lib\Common.ps1'
$HdtLib     = Join-Path $KernelDir 'lib\Hdt.ps1'

function Wait-End {
  if ($NoPause) { return }
  Write-Host ''
  try { Read-Host '按回车键退出' | Out-Null } catch { }
}

if (-not (Test-Path -LiteralPath $CommonPath)) {
  Write-Host ('[x] 缺少公共库：' + $CommonPath)
  exit 1
}
. $CommonPath

Write-Step '修复 HDT 配置'

if (-not (Test-Path -LiteralPath $HdtLib)) {
  Write-Err ('缺少 lib\Hdt.ps1：' + $HdtLib + '（请重新解压完整安装包）')
  Wait-End
  exit 1
}
try {
  . $HdtLib
} catch {
  Write-Err ('加载 lib\Hdt.ps1 失败：' + $_.Exception.Message)
  Wait-End
  exit 1
}

if (-not (Get-Command 'Install-HdtProxy' -ErrorAction SilentlyContinue)) {
  Write-Err 'lib\Hdt.ps1 里没有 Install-HdtProxy，无法修复'
  Wait-End
  exit 1
}

# 端口只用于显示
$local = Get-Tier7Local
$port = [int]$local.proxyPort
if ($port -le 0) {
  $cfg = Get-Tier7Config
  try { $port = [int]$cfg.proxyPort } catch { $port = 28317 }
}
Write-Info ('目标代理：127.0.0.1:' + $port)

# 先看一眼有没有装
$status = $null
if (Get-Command 'Get-HdtStatus' -ErrorAction SilentlyContinue) {
  try { $status = Get-HdtStatus } catch { $status = $null }
}
if ($status) {
  if (-not $status.found) {
    Write-Warn '未检测到 HDT（没装或装在别处）。装好 HDT 后再双击本项即可。'
    Wait-End
    exit 0
  }
  if ($status.config) { Write-Info ('配置文件：' + $status.config) }
  if ($status.running) { Write-Info 'HDT 正在运行，改完配置需要重启 HDT 才生效' }
  if ($status.patched -and -not $Force) {
    Write-Ok '配置里已经指向本机内核，无需修改'
    Wait-End
    exit 0
  }
}

# 动手
$result = $null
try {
  if ($Force) { $result = Install-HdtProxy -Force }
  else { $result = Install-HdtProxy }
} catch {
  Write-Err ('修复失败：' + $_.Exception.Message)
  Wait-End
  exit 1
}

if (-not $result) {
  Write-Err 'Install-HdtProxy 没有返回结果'
  Wait-End
  exit 1
}

$fixed   = 0
$already = 0
$failed  = 0
try { $fixed   = [int]$result.fixed } catch { $fixed = 0 }
try { $already = [int]$result.already } catch { $already = 0 }
try { $failed  = [int]$result.failed } catch { $failed = 0 }

if ($result.paths) {
  foreach ($pth in @($result.paths)) { if ($pth) { Write-Info ('配置文件：' + $pth) } }
}
if ($result.backup) { Write-Info ('备份：' + [string]$result.backup) }

if ($failed -gt 0) {
  Write-Err ('有 ' + $failed + ' 个配置文件没改成（可能被 HDT 占用：先关掉 HDT 再试）')
  Wait-End
  exit 1
}
if ($fixed -gt 0) {
  Write-Ok ('已修复 ' + $fixed + ' 个配置')
} elseif ($already -gt 0) {
  Write-Ok '配置本来就是对的'
} else {
  Write-Warn '没有可修改的配置文件（HDT 可能还没生成配置：先启动一次 HDT 再试）'
}

if ($status -and $status.running) {
  Write-Info '记得重启 HDT 让配置生效'
} else {
  Write-Info '下次启动 HDT 时生效'
}

Wait-End
exit 0
