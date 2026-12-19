#Requires -Version 5.1
<#
  diag.ps1 — Tier7 诊断报告生成器
  ---------------------------------------------------------------------------
  兼容 Windows PowerShell 5.1；不使用 Get-CimInstance（受限环境下会被拒绝访问）。
  每节独立 try/catch，任何一段失败都不中断整份报告（写 “(读取失败: 原因)”）。
  证书口令与 Clash 密钥一律掩码为 ***，绝不写进报告。

  用法：
    powershell -NoProfile -ExecutionPolicy Bypass -File kernel\diag.ps1
    powershell -NoProfile -ExecutionPolicy Bypass -File kernel\diag.ps1 -NoDialog
    powershell -NoProfile -ExecutionPolicy Bypass -File kernel\diag.ps1 -OutDir D:\temp

  输出：<仓库根>\诊断报告-yyyyMMdd-HHmmss.txt（UTF-8 with BOM）
#>
[CmdletBinding()]
param(
  [string]$OutDir = '',
  [switch]$NoDialog
)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

# ------------------------------------------------------------------ 路径
$script:KernelDir = $PSScriptRoot
if (-not $script:KernelDir) {
  try { $script:KernelDir = (Get-Location -ErrorAction Stop).Path } catch { $script:KernelDir = '.' }
}
$script:LibDir  = Join-Path $script:KernelDir 'lib'
$script:RootDir = Split-Path -Parent $script:KernelDir
if (-not $script:RootDir) { $script:RootDir = $script:KernelDir }

# ------------------------------------------------------------------ 公共库（dot-source，失败则各节自行降级）
$script:CommonPath   = Join-Path $script:LibDir 'Common.ps1'
$script:CommonLoaded = $false
$script:CommonError  = ''
try {
  if (-not (Test-Path -LiteralPath $script:CommonPath)) {
    $script:CommonError = '文件不存在'
  } else {
    . $script:CommonPath
    $script:CommonLoaded = $true
  }
} catch {
  $script:CommonLoaded = $false
  $script:CommonError  = $_.Exception.Message
}

# ------------------------------------------------------------------ 报告缓冲
$script:Lines = New-Object System.Collections.ArrayList

function Add-Line {
  param([string]$Text = '')
  [void]$script:Lines.Add($Text)
}

function Add-Section {
  param([int]$Number, [string]$Title)
  Add-Line ''
  Add-Line ('[' + $Number + '] ' + $Title)
  Add-Line ('-' * 68)
}

function Get-YesNo {
  param($Value)
  if ($Value) { return '是' }
  return '否'
}

function Format-DiagValue {
  param($Value)
  if ($null -eq $Value) { return '(无)' }
  if ($Value -is [bool]) { return (Get-YesNo $Value) }
  $s = [string]$Value
  if ($s.Trim().Length -eq 0) { return '(无)' }
  return $s
}

function Add-Field {
  param([string]$Name, $Value)
  $v = Format-DiagValue $Value
  $v = $v -replace "`r`n", ' / '
  $v = $v -replace "`n", ' / '
  Add-Line ('  ' + $Name + ': ' + $v)
}

function Add-Note {
  param([string]$Text)
  Add-Line ('  ' + $Text)
}

function Add-Fail {
  param([string]$What, $ErrorRecord)
  $msg = ''
  if ($ErrorRecord) {
    try { $msg = [string]$ErrorRecord.Exception.Message } catch { $msg = '' }
    if (-not $msg) { $msg = [string]$ErrorRecord }
  }
  if (-not $msg) { $msg = '未知错误' }
  $msg = $msg -replace "`r`n", ' '
  $msg = $msg -replace "`n", ' '
  $msg = $msg -replace "`t", ' '
  $msg = $msg -replace '\s{2,}', ' '
  if ($msg.Length -gt 400) { $msg = $msg.Substring(0, 400) + ' …(已截断)' }
  Add-Line ('  ' + $What + '(读取失败: ' + $msg + ')')
}

function Format-DiagSize {
  param($Bytes)
  if ($null -eq $Bytes) { return '' }
  try { $b = [double]$Bytes } catch { return '' }
  if ($b -ge 1048576) { return ('{0:N1} MB' -f ($b / 1048576)) }
  if ($b -ge 1024)    { return ('{0:N1} KB' -f ($b / 1024)) }
  return ([string][int]$b + ' B')
}

function Get-MaskUser {
  param([string]$Name)
  if (-not $Name) { return '(未知)' }
  if ($Name.Length -le 1) { return '*' }
  return $Name.Substring(0, 1) + ('*' * ($Name.Length - 1))
}

function Get-MaskSecret {
  param([string]$Secret)
  if (-not $Secret) { return '(空)' }
  if ($Secret.Length -ge 2) { return $Secret.Substring(0, 2) + '***' }
  return '*' + '***'
}

function Test-DiagCmd {
  param([string]$Name)
  try { return [bool](Get-Command -Name $Name -ErrorAction SilentlyContinue) } catch { return $false }
}

function Get-DiagProp {
  param($Obj, [string]$Name, $Default = $null)
  if ($null -eq $Obj) { return $Default }
  try {
    if ($Obj.PSObject.Properties.Name -contains $Name) {
      $v = $Obj.$Name
      if ($null -ne $v) { return $v }
    }
  } catch { }
  return $Default
}

# ------------------------------------------------------------------ local.json（缓存一次）
$script:LocalLoaded = $false
$script:LocalCache  = $null
function Get-DiagLocalState {
  if ($script:LocalLoaded) { return $script:LocalCache }
  $script:LocalLoaded = $true
  try {
    if (Test-DiagCmd 'Get-Tier7Local') {
      $script:LocalCache = Get-Tier7Local
    } else {
      $lp = Join-Path $script:KernelDir 'local.json'
      if (Test-Path -LiteralPath $lp) {
        $script:LocalCache = Get-Content -LiteralPath $lp -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
      }
    }
  } catch { $script:LocalCache = $null }
  return $script:LocalCache
}

# ------------------------------------------------------------------ node.exe -v（5 秒超时）
function Get-DiagNodeVersion {
  param([string]$Path, [int]$TimeoutMs = 5000)
  if (-not (Test-Path -LiteralPath $Path)) { return '(node.exe 不存在，未执行)' }
  $p = $null
  try {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName               = $Path
    $psi.Arguments              = '-v'
    $psi.UseShellExecute        = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.CreateNoWindow         = $true
    $psi.WorkingDirectory       = $script:KernelDir
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    [void]$p.Start()
    if (-not $p.WaitForExit($TimeoutMs)) {
      try { $p.Kill() } catch { }
      return ('(超时 ' + [int]($TimeoutMs / 1000) + 's，已终止)')
    }
    $out = ''
    try { $out = $p.StandardOutput.ReadToEnd() } catch { $out = '' }
    $err = ''
    try { $err = $p.StandardError.ReadToEnd() } catch { $err = '' }
    $out = ([string]$out).Trim()
    $err = ([string]$err).Trim()
    if ($out) { return $out + '  (exit ' + $p.ExitCode + ')' }
    if ($err) { return ('(无输出, exit ' + $p.ExitCode + ': ' + $err + ')') }
    return ('(无输出, exit ' + $p.ExitCode + ')')
  } catch {
    return ('(执行失败: ' + $_.Exception.Message + ')')
  } finally {
    if ($p) { try { $p.Dispose() } catch { } }
  }
}

# ------------------------------------------------------------------ 证书库查询
function Find-DiagCertByThumbprint {
  param([string]$StorePath, [string]$ThumbprintUpper, $ErrorOut)
  # 返回 @{ 状态='ok'|'err'; Cert=对象 }；错误写进 $ErrorOut[0]
  $res = @{ Status = 'ok'; Cert = $null }
  try {
    if (-not $ThumbprintUpper) { return $res }
    if (-not (Test-Path -LiteralPath $StorePath)) { return $res }
    $all = @(Get-ChildItem -LiteralPath $StorePath -ErrorAction Stop)
    foreach ($c in $all) {
      if ($c.Thumbprint) {
        if ([string]$c.Thumbprint -eq $ThumbprintUpper) { $res.Cert = $c; break }
      }
    }
  } catch {
    $res.Status = 'err'
    try { $ErrorOut[0] = $_.Exception.Message } catch { }
  }
  return $res
}

# ------------------------------------------------------------------ 端口探测（不依赖 Get-NetTCPConnection）
# 本机 Get-NetTCPConnection 可能"拒绝访问"（和 CIM 一样受限），
# 所以先用 TCP 连接实测，再用 netstat 兜底找占用进程。
function Test-DiagTcpPort {
  param([int]$Port, [string]$Target = '127.0.0.1', [int]$TimeoutMs = 400)
  if ($Port -le 0) { return $false }
  $c = $null
  try {
    $c = New-Object System.Net.Sockets.TcpClient
    $iar = $c.BeginConnect($Target, $Port, $null, $null)
    $waited = $iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)
    if (-not $waited) { return $false }
    try { $c.EndConnect($iar) } catch { return $false }
    return $true
  } catch {
    return $false
  } finally {
    if ($c) { try { $c.Close() } catch { } }
  }
}

function Get-DiagNetstatOwner {
  param([int]$Port)
  if ($Port -le 0) { return $null }
  try {
    $lines = @(& netstat.exe -ano -p tcp 2>$null)
  } catch {
    return $null
  }
  foreach ($ln in $lines) {
    if ($ln -notmatch 'LISTENING') { continue }
    $cols = @(($ln.Trim()) -split '\s+')
    if ($cols.Count -lt 5) { continue }
    $m = [regex]::Match([string]$cols[1], ':(\d+)$')
    if (-not $m.Success) { continue }
    $listPort = 0
    if (-not [int]::TryParse($m.Groups[1].Value, [ref]$listPort)) { continue }
    if ($listPort -ne $Port) { continue }
    $procId = 0
    [void][int]::TryParse([string]$cols[$cols.Count - 1], [ref]$procId)
    $pname = ''
    if ($procId -gt 0) {
      $pr = $null
      try { $pr = Get-Process -Id $procId -ErrorAction SilentlyContinue } catch { $pr = $null }
      if ($pr) { $pname = [string]$pr.ProcessName }
      if (-not $pname) { $pname = Get-DiagTasklistName -ProcId $procId }
    }
    return [pscustomobject]@{ Pid = $procId; Name = $pname; Path = ''; Source = 'netstat' }
  }
  return $null
}

function Get-DiagTasklistName {
  param([int]$ProcId)
  if ($ProcId -le 0) { return '' }
  try {
    $csv = @(& tasklist.exe /FI ("PID eq " + $ProcId) /NH /FO CSV 2>$null)
  } catch {
    return ''
  }
  foreach ($ln in $csv) {
    $s = ([string]$ln).Trim()
    if (-not $s) { continue }
    if ($s -match '^(?i).*无运行中的任务|^INFO:') { continue }
    if (-not $s.StartsWith('"')) { continue }
    $cols = @($s -split '","')
    if ($cols.Count -lt 2) { continue }
    $n = $cols[0].Trim('"')
    $pidCol = $cols[1].Trim('"')
    if ($pidCol -eq [string]$ProcId -and $n) { return $n }
  }
  return ''
}

# ------------------------------------------------------------------ 报告文件名（先算好，便于写进正文）
$stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
$reportDir = $script:RootDir
if ($OutDir) {
  try { $reportDir = [System.IO.Path]::GetFullPath($OutDir) } catch { $reportDir = $script:RootDir }
}
$reportName = '诊断报告-' + $stamp + '.txt'
$reportPath = Join-Path $reportDir $reportName

# ------------------------------------------------------------------ 报告头
Add-Line ('=' * 68)
Add-Line 'Tier7 诊断报告'
Add-Line ('=' * 68)
Add-Line '说明: 证书口令与 Clash 密钥一律以 *** 掩码，本报告不包含任何明文口令。'
Add-Line ''

# ================================================================== 1. 系统环境
try {
  Add-Section 1 '系统环境'

  Add-Field '生成时间' (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
  Add-Field '生成脚本' ([string]$PSCommandPath)

  $cn = $env:COMPUTERNAME
  if (-not $cn) { try { $cn = [System.Environment]::MachineName } catch { $cn = '' } }
  Add-Field '计算机名' $cn

  $un = $env:USERNAME
  if (-not $un) { try { $un = [System.Environment]::UserName } catch { $un = '' } }
  Add-Field '用户' ((Get-MaskUser ([string]$un)) + '  (已掩码)')

  if ($env:USERDOMAIN) { Add-Field '用户域' $env:USERDOMAIN }
  if ($env:USERPROFILE) { Add-Field '用户目录' $env:USERPROFILE }

  # Windows 版本：读注册表，不用 Get-CimInstance
  $win = ''
  try {
    $cv = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
    $parts = @()
    if ($cv.ProductName)     { $parts += [string]$cv.ProductName }
    if ($cv.DisplayVersion)  { $parts += [string]$cv.DisplayVersion }
    elseif ($cv.ReleaseId)   { $parts += [string]$cv.ReleaseId }
    $build = ''
    if ($cv.CurrentBuild) { $build = [string]$cv.CurrentBuild }
    if ($cv.UBR)          { $build = $build + '.' + [string]$cv.UBR }
    if ($build) { $parts += ('Build ' + $build) }
    if ($cv.EditionID) { $parts += ('Edition ' + [string]$cv.EditionID) }
    $win = ($parts -join ' § ')
    $win = $win -replace ' § ', ' / '
  } catch {
    $win = ''
  }
  if (-not $win) {
    try { $win = [System.Environment]::OSVersion.VersionString } catch { $win = '(未知)' }
  }
  Add-Field 'Windows 版本' $win

  $psv = ''
  try { $psv = $PSVersionTable.PSVersion.ToString() } catch { $psv = '(未知)' }
  $psed = ''
  try { if ($PSVersionTable.PSEdition) { $psed = [string]$PSVersionTable.PSEdition } } catch { $psed = '' }
  if ($psed) { $psv = $psv + '  (' + $psed + ')' }
  Add-Field 'PowerShell 版本' $psv
  Add-Field '脚本宿主' ([string][System.Diagnostics.Process]::GetCurrentProcess().ProcessName)

  $os64 = ''
  try { $os64 = Get-YesNo ([System.Environment]::Is64BitOperatingSystem) } catch { $os64 = '(未知)' }
  Add-Field '操作系统 64 位' $os64

  $pr64 = ''
  try { $pr64 = Get-YesNo ([System.Environment]::Is64BitProcess) } catch { $pr64 = '(未知)' }
  Add-Field '当前进程 64 位' $pr64

  Add-Field '报告文件' $reportPath

  Write-Host '  [OK] 1 系统环境'
} catch {
  Add-Fail '本节' $_
  Write-Host ('  [x] 1 系统环境: ' + $_.Exception.Message) -ForegroundColor Red
}

# ================================================================== 2. 目录与文件
try {
  Add-Section 2 '目录与文件'

  $rootExists = $false
  try { $rootExists = Test-Path -LiteralPath $script:RootDir } catch { $rootExists = $false }
  Add-Field '仓库根目录' $script:RootDir
  Add-Field '仓库根存在' (Get-YesNo $rootExists)

  $kernelExists = $false
  try { $kernelExists = Test-Path -LiteralPath $script:KernelDir } catch { $kernelExists = $false }
  Add-Field 'kernel 路径' $script:KernelDir
  Add-Field 'kernel 存在' (Get-YesNo $kernelExists)
  Add-Field '公共库 Common.ps1' ((Get-YesNo $script:CommonLoaded) + '  [' + $script:CommonPath + ']')
  if (-not $script:CommonLoaded -and $script:CommonError) {
    Add-Note ('(公共库未加载: ' + $script:CommonError + ')')
  }

  $items = @(
    'node.exe',
    'proxy.js',
    'dashboard.html',
    'heroes.json',
    'config.json',
    'local.json'
  )
  foreach ($name in $items) {
    $p = Join-Path $script:KernelDir $name
    $ex = $false
    try { $ex = Test-Path -LiteralPath $p } catch { $ex = $false }
    $extra = ''
    if ($ex) {
      try {
        $fi = Get-Item -LiteralPath $p -ErrorAction Stop
        if ($fi.PSIsContainer -eq $false) { $extra = '  ' + (Format-DiagSize $fi.Length) }
      } catch { $extra = '' }
    }
    Add-Field $name ((Get-YesNo $ex) + $extra + '  [' + $p + ']')
  }

  # node.exe 版本（5 秒超时）
  $nodePath = Join-Path $script:KernelDir 'node.exe'
  $localState = Get-DiagLocalState
  $nodeFromLocal = Get-DiagProp $localState 'nodePath'
  if ($nodeFromLocal) {
    if (Test-Path -LiteralPath ([string]$nodeFromLocal)) { $nodePath = [string]$nodeFromLocal }
  }
  Add-Field 'node.exe 路径' $nodePath
  Add-Field 'node.exe 版本' (Get-DiagNodeVersion -Path $nodePath -TimeoutMs 5000)

  Write-Host '  [OK] 2 目录与文件'
} catch {
  Add-Fail '本节' $_
  Write-Host ('  [x] 2 目录与文件: ' + $_.Exception.Message) -ForegroundColor Red
}

# ================================================================== 3. 证书
try {
  Add-Section 3 '证书'

  $localState = Get-DiagLocalState
  $cert = Get-DiagProp $localState 'cert'

  if ($null -eq $cert) {
    Add-Note '(local.json 中没有证书信息，可能尚未初始化)'
  } else {
    $tp   = [string](Get-DiagProp $cert 'thumbprint' '')
    $na   = Get-DiagProp $cert 'notAfter'
    $pfx  = [string](Get-DiagProp $cert 'pfx' '')
    $tr   = Get-DiagProp $cert 'trusted'

    Add-Field 'thumbprint' $tp
    Add-Field 'local.json 记录的到期时间' $na

    if (-not $pfx) { $pfx = Join-Path $script:KernelDir 'cert.pfx' }
    $pfxExists = $false
    try { $pfxExists = Test-Path -LiteralPath $pfx } catch { $pfxExists = $false }
    Add-Field 'pfx 文件' $pfx
    Add-Field 'pfx 存在' (Get-YesNo $pfxExists)
    if ($pfxExists) {
      try {
        $pfxFi = Get-Item -LiteralPath $pfx -ErrorAction Stop
        Add-Field 'pfx 大小' (Format-DiagSize $pfxFi.Length)
        Add-Field 'pfx 修改时间' $pfxFi.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
      } catch { Add-Fail 'pfx 属性' $_ }
    }
    Add-Field 'local.json 记录的 trusted' $tr
    Add-Field '证书口令' '***  (按策略不输出)'

    $tpU = ''
    if ($tp) {
      try { $tpU = $tp.ToUpper().Replace(' ', '').Replace([string][char]0x200B, '') } catch { $tpU = $tp.ToUpper() }
    }

    if (-not $tpU) {
      Add-Note '(thumbprint 为空，无法核对证书库)'
    } else {
      # CurrentUser\Root
      $errRoot = @('')
      $rootRes = @{ Status = 'ok'; Cert = $null }
      try { $rootRes = Find-DiagCertByThumbprint -StorePath 'Cert:\CurrentUser\Root' -ThumbprintUpper $tpU -ErrorOut $errRoot } catch { $rootRes = @{ Status = 'err'; Cert = $null } }
      if ($rootRes.Status -eq 'err') {
        Add-Fail 'Cert:\CurrentUser\Root 查询' ([string]$errRoot[0])
      } else {
        $inRoot = ($null -ne $rootRes.Cert)
        Add-Field '在 Cert:\CurrentUser\Root 中' (Get-YesNo $inRoot)
        if ($inRoot) {
          try { Add-Field 'Root 中证书到期' $rootRes.Cert.NotAfter.ToString('yyyy-MM-dd HH:mm:ss') } catch { }
        }
      }

      # CurrentUser\My
      $errMy = @('')
      $myRes = @{ Status = 'ok'; Cert = $null }
      try { $myRes = Find-DiagCertByThumbprint -StorePath 'Cert:\CurrentUser\My' -ThumbprintUpper $tpU -ErrorOut $errMy } catch { $myRes = @{ Status = 'err'; Cert = $null } }
      if ($myRes.Status -eq 'err') {
        Add-Fail 'Cert:\CurrentUser\My 查询' ([string]$errMy[0])
      } else {
        $inMy = ($null -ne $myRes.Cert)
        Add-Field '在 Cert:\CurrentUser\My 中' (Get-YesNo $inMy)
        if ($inMy) {
          try {
            Add-Field 'My 中证书到期' $myRes.Cert.NotAfter.ToString('yyyy-MM-dd HH:mm:ss')
            Add-Field 'My 中证书主题' $myRes.Cert.Subject
            $left = 0
            try { $left = [int][Math]::Floor(($myRes.Cert.NotAfter - (Get-Date)).TotalDays) } catch { $left = 0 }
            Add-Field '剩余天数' $left
          } catch { }
        }
      }

      if ($null -ne $rootRes.Cert -and $null -ne $myRes.Cert) {
        Add-Note '证书已安装且被当前用户根存储信任'
      } elseif ($null -ne $myRes.Cert -and $null -eq $rootRes.Cert) {
        Add-Note '(证书在个人存储但未装入受信任根，需要重新安装)'
      } elseif ($null -eq $myRes.Cert -and $null -ne $rootRes.Cert) {
        Add-Note '(根存储有该证书但个人存储没有，私钥可能已丢失)'
      } else {
        Add-Note '(证书库里都没找到，可能尚未初始化或已被删除)'
      }
    }
  }

  Write-Host '  [OK] 3 证书'
} catch {
  Add-Fail '本节' $_
  Write-Host ('  [x] 3 证书: ' + $_.Exception.Message) -ForegroundColor Red
}

# ================================================================== 4. Clash
try {
  Add-Section 4 'Clash'

  $localState = Get-DiagLocalState
  $lc = Get-DiagProp $localState 'clash'

  # 进程（Get-Process，不用 CIM）
  $clashProcs = @()
  try {
    $clashProcs = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match '(?i)clash' })
  } catch {
    $clashProcs = @()
    Add-Fail '进程枚举' $_
  }
  if ($clashProcs.Count -gt 0) {
    $names = @()
    foreach ($p in $clashProcs) {
      $names += ([string]$p.ProcessName + '(' + [string]$p.Id + ')')
    }
    Add-Field '进程' ('运行中: ' + ($names -join ', '))
    $firstPath = ''
    foreach ($p in $clashProcs) {
      try { if ($p.Path) { $firstPath = [string]$p.Path; break } } catch { }
    }
    Add-Field '进程可执行文件' $firstPath
  } else {
    Add-Field '进程' '未运行（未检测到 clash 进程）'
  }

  # clash.json（proxy.js 兼容文件）
  $cjPath = Join-Path $script:KernelDir 'clash.json'
  $cj = $null
  $cjExists = $false
  try { $cjExists = Test-Path -LiteralPath $cjPath } catch { $cjExists = $false }
  if ($cjExists) {
    try {
      $cj = Get-Content -LiteralPath $cjPath -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
      Add-Field 'clash.json' ('存在  [' + $cjPath + ']')
    } catch {
      $cj = $null
      Add-Fail 'clash.json 解析' $_
    }
  } else {
    Add-Field 'clash.json' ('不存在  [' + $cjPath + ']')
  }

  $api   = [string](Get-DiagProp $cj 'api' '')
  $sec   = [string](Get-DiagProp $cj 'secret' '')
  $group = [string](Get-DiagProp $cj 'group' '')
  $mixed = Get-DiagProp $cj 'mixedPort' 0

  if (-not $api)   { $api   = [string](Get-DiagProp $lc 'api' '') }
  if (-not $sec)   { $sec   = [string](Get-DiagProp $lc 'secret' '') }
  if (-not $group) { $group = [string](Get-DiagProp $lc 'group' '') }
  if (-not $mixed -or [int]$mixed -le 0) {
    $mt = Get-DiagProp $lc 'mixedPort' 0
    if ($mt) { $mixed = $mt }
  }

  if ($api)   { Add-Field 'api' $api } else { Add-Field 'api' '(未探测到)' }
  Add-Field 'secret' ((Get-MaskSecret $sec) + '  (已掩码)')
  if ($group) { Add-Field 'group' $group } else { Add-Field 'group' '(未探测到)' }
  if ($mixed -and [int]$mixed -gt 0) { Add-Field 'mixedPort' ([int]$mixed) } else { Add-Field 'mixedPort' '(未探测到)' }

  $exeLocal = [string](Get-DiagProp $lc 'exe' '')
  if ($exeLocal) {
    $exeExists = $false
    try { $exeExists = Test-Path -LiteralPath $exeLocal } catch { $exeExists = $false }
    Add-Field 'local.json 记录的 exe' ($exeLocal + '  (存在: ' + (Get-YesNo $exeExists) + ')')
  }

  # 控制口 /version（Common 的 Invoke-Tier7Http，800ms）
  if (-not $api) {
    Add-Field '控制口 /version' '跳过（没有可用的 api 地址）'
  } elseif (-not (Test-DiagCmd 'Invoke-Tier7Http')) {
    Add-Field '控制口 /version' '跳过（公共库 Invoke-Tier7Http 不可用）'
  } else {
    $base = $api
    $base = $base.TrimEnd('/')
    $verUrl = $base + '/version'
    $r = $null
    try { $r = Invoke-Tier7Http -Url $verUrl -Secret $sec -TimeoutMs 800 } catch { $r = $null }
    if (($null -eq $r -or -not $r.ok) -and $sec) {
      # 带密钥失败时再试一次空密钥
      try { $r2 = Invoke-Tier7Http -Url $verUrl -TimeoutMs 800; if ($r2 -and $r2.ok) { $r = $r2 } } catch { }
    }
    if ($r -and $r.ok) {
      Add-Field '控制口 /version' ('可达  HTTP ' + [int]$r.status + '  [' + $verUrl + ']')
    } else {
      $why = ''
      if ($r) { $why = [string]$r.error }
      if (-not $why) { $why = '连接失败/超时' }
      $st = 0
      if ($r) { $st = [int]$r.status }
      Add-Field '控制口 /version' ('不可达  ' + $why + '  [' + $verUrl + ']')
      if ($st -gt 0) { Add-Note ('HTTP 状态: ' + $st) }
    }
  }

  Write-Host '  [OK] 4 Clash'
} catch {
  Add-Fail '本节' $_
  Write-Host ('  [x] 4 Clash: ' + $_.Exception.Message) -ForegroundColor Red
}

# ================================================================== 5. HDT
try {
  Add-Section 5 'HDT（Hearthstone Deck Tracker）'

  $localState = Get-DiagLocalState
  $lh = Get-DiagProp $localState 'hdt'
  $hdtLib = Join-Path $script:LibDir 'Hdt.ps1'
  $hdtLibExists = $false
  try { $hdtLibExists = Test-Path -LiteralPath $hdtLib } catch { $hdtLibExists = $false }

  if (-not $hdtLibExists) {
    Add-Note ('lib\Hdt.ps1 不存在 —— 库缺失，跳过 HDT 检查  [' + $hdtLib + ']')
  } else {
    $libLoaded = $false
    # 先做语法自检：语法/编码坏了就不 dot-source（否则报错信息又长又乱）
    $hdtParseOk = $true
    try {
      $hdtTok = $null
      $hdtPerr = $null
      [void][System.Management.Automation.Language.Parser]::ParseFile($hdtLib, [ref]$hdtTok, [ref]$hdtPerr)
      $hdtErrArr = @($hdtPerr)
      if ($hdtErrArr.Count -gt 0) {
        $hdtParseOk = $false
        $firstLine = 0
        try { $firstLine = [int]$hdtErrArr[0].Extent.StartLineNumber } catch { $firstLine = 0 }
        Add-Fail ('lib\Hdt.ps1 语法错误 ' + $hdtErrArr.Count + ' 处（第 ' + $firstLine + ' 行起），无法加载') ([string]$hdtErrArr[0].Message)
        Add-Note '(常见原因: ps1 缺 UTF-8 BOM，PowerShell 5.1 按 ANSI 读取导致中文引号错位)'
      }
    } catch {
      $hdtParseOk = $true
    }

    if ($hdtParseOk) {
      try {
        . $hdtLib
        $libLoaded = $true
      } catch {
        Add-Fail 'lib\Hdt.ps1 加载' $_
      }
    }

    if ($libLoaded) {
      if (-not (Test-DiagCmd 'Get-HdtStatus')) {
        Add-Note '(lib\Hdt.ps1 未导出 Get-HdtStatus，跳过状态检查)'
      } else {
        $st = $null
        try { $st = Get-HdtStatus } catch { Add-Fail 'Get-HdtStatus' $_ }
        if ($null -eq $st) {
          Add-Note '(Get-HdtStatus 未返回结果)'
        } else {
          Add-Field '是否找到' (Get-DiagProp $st 'found' $null)
          Add-Field '是否运行中' (Get-DiagProp $st 'running' $null)
          Add-Field '配置文件' (Get-DiagProp $st 'config' '')
          Add-Field '是否已打补丁' (Get-DiagProp $st 'patched' $null)
        }
      }

      # exe 路径
      $hdtExe = ''
      if (Test-DiagCmd 'Find-HdtInstall') {
        try {
          $inst = @(Find-HdtInstall -ErrorAction SilentlyContinue)
          if ($inst -and $inst.Count -gt 0) {
            Add-Field '检出安装数量' $inst.Count
            $i = 0
            foreach ($one in $inst) {
              $i++
              if ($i -gt 5) { break }
              $exeI = [string](Get-DiagProp $one 'exe' '')
              $cfgI = [string](Get-DiagProp $one 'config' '')
              $srcI = [string](Get-DiagProp $one 'source' '')
              $lineI = $exeI
              if ($cfgI) { $lineI = $lineI + '  |  config: ' + $cfgI }
              if ($srcI) { $lineI = $lineI + '  |  来源: ' + $srcI }
              Add-Field ('安装 #' + $i) $lineI
              if ($i -eq 1 -and $exeI) { $hdtExe = $exeI }
            }
          } else {
            Add-Note '(Find-HdtInstall 未找到安装)'
          }
        } catch {
          Add-Fail 'Find-HdtInstall' $_
        }
      } else {
        Add-Note '(lib\Hdt.ps1 未导出 Find-HdtInstall)'
      }

      if (-not $hdtExe) { $hdtExe = [string](Get-DiagProp $lh 'exe' '') }
      if ($hdtExe) {
        $exeOk = $false
        try { $exeOk = Test-Path -LiteralPath $hdtExe } catch { $exeOk = $false }
        Add-Field 'exe 路径' ($hdtExe + '  (存在: ' + (Get-YesNo $exeOk) + ')')
      } else {
        Add-Field 'exe 路径' '(未检测到)'
      }

      # 兜底：直接看配置文件里是否已有本机代理地址
      $cfgPath = [string](Get-DiagProp $lh 'config' '')
      if ($cfgPath) {
        $cfgOk = $false
        try { $cfgOk = Test-Path -LiteralPath $cfgPath } catch { $cfgOk = $false }
        if ($cfgOk) {
          try {
            $pp = [int](Get-DiagProp $localState 'proxyPort' 0)
            if ($pp -le 0) { $pp = 28317 }
            $needle = '127.0.0.1:' + $pp
            $body = [string](Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 -ErrorAction Stop)
            $hit = $body -like ('*' + $needle + '*')
            Add-Field '配置内含本机代理' ((Get-YesNo $hit) + '  (匹配 ' + $needle + ')')
          } catch {
            Add-Fail 'HDT 配置内容读取' $_
          }
        } else {
          Add-Field 'local.json 记录的配置文件' ($cfgPath + '  (不存在)')
        }
      }
    }
  }

  Write-Host '  [OK] 5 HDT'
} catch {
  Add-Fail '本节' $_
  Write-Host ('  [x] 5 HDT: ' + $_.Exception.Message) -ForegroundColor Red
}

# ================================================================== 6. 端口
try {
  Add-Section 6 '端口'

  $localState = Get-DiagLocalState
  $pProxy = 0
  $pAdmin = 0
  $ppv = Get-DiagProp $localState 'proxyPort' 0
  if ($ppv) { try { $pProxy = [int]$ppv } catch { $pProxy = 0 } }
  $pav = Get-DiagProp $localState 'adminPort' 0
  if ($pav) { try { $pAdmin = [int]$pav } catch { $pAdmin = 0 } }

  $srcPorts = 'local.json'
  if ($pProxy -le 0) {
    $srcPorts = '默认值'
    $cfg = $null
    if (Test-DiagCmd 'Get-Tier7Config') {
      try { $cfg = Get-Tier7Config } catch { $cfg = $null }
    }
    if ($cfg) {
      $cp = Get-DiagProp $cfg 'proxyPort' 0
      if ($cp) { try { $pProxy = [int]$cp; $srcPorts = 'config.json' } catch { $pProxy = 0 } }
    }
    if ($pProxy -le 0) { $pProxy = 28317 }
  }
  if ($pAdmin -le 0) { $pAdmin = $pProxy + 1 }

  Add-Field '端口来源' $srcPorts

  # Get-NetTCPConnection 在本机可能被拒（和 CIM 同理），先探一下可用性
  $netTcpOk = $false
  try {
    [void](Get-NetTCPConnection -State Listen -LocalPort 1 -ErrorAction Stop)
    $netTcpOk = $true
  } catch {
    $netTcpOk = $false
  }
  Add-Field 'Get-NetTCPConnection 可用' (Get-YesNo $netTcpOk)
  if (-not $netTcpOk) {
    Add-Note '(本机拒绝访问，端口探测改用 TCP 连接实测 + netstat 找占用进程)'
  }

  $targets = @(
    @{ Name = '代理主口'; Port = $pProxy },
    @{ Name = '管理口';   Port = $pAdmin }
  )

  foreach ($t in $targets) {
    $port = [int]$t.Port

    # ① 公共库的 Test-PortListening（依赖 Get-NetTCPConnection）
    $listenCommon = $false
    if (Test-DiagCmd 'Test-PortListening') {
      try { $listenCommon = [bool](Test-PortListening -Port $port) } catch { $listenCommon = $false }
    }
    # ② TCP 连接实测（不受权限限制，更可信）
    $listenTcp = Test-DiagTcpPort -Port $port -TimeoutMs 400

    $listening = $false
    if ($listenTcp) { $listening = $true } elseif ($listenCommon) { $listening = $true }

    $methods = 'TCP实测=' + (Get-YesNo $listenTcp) + ' / Get-NetTCPConnection=' + (Get-YesNo $listenCommon)

    $owner = ''
    $ownerSrc = ''
    if ($listening) {
      $o = $null
      if (Test-DiagCmd 'Get-PortOwner') {
        try { $o = Get-PortOwner -Port $port } catch { $o = $null }
      }
      if ($o) { $ownerSrc = 'Get-PortOwner' } else {
        $o = Get-DiagNetstatOwner -Port $port
        if ($o) { $ownerSrc = 'netstat' }
      }
      if ($o) {
        $oName = [string](Get-DiagProp $o 'Name' '')
        $oPid  = [string](Get-DiagProp $o 'Pid' '')
        $oPath = [string](Get-DiagProp $o 'Path' '')
        if (-not $oName) { $oName = '(未知进程)' }
        $owner = $oName + '(PID ' + $oPid + ')'
        if ($oPath) { $owner = $owner + '  ' + $oPath }
      } else {
        $owner = '(占用进程未知)'
      }
    }

    if ($listening) {
      $line = '监听中  占用: ' + $owner
      if ($ownerSrc) { $line = $line + '  [来源 ' + $ownerSrc + ']' }
      $line = $line + '  (' + $methods + ')'
    } else {
      $line = '未监听  (' + $methods + ')'
    }
    Add-Field ($t.Name + ' ' + [string]$port) $line
  }

  Write-Host '  [OK] 6 端口'
} catch {
  Add-Fail '本节' $_
  Write-Host ('  [x] 6 端口: ' + $_.Exception.Message) -ForegroundColor Red
}

# ================================================================== 7. 运行状态
try {
  Add-Section 7 '运行状态（内核 /status 摘要）'

  if (-not (Test-DiagCmd 'Get-KernelState')) {
    Add-Note '(公共库 Get-KernelState 不可用，跳过)'
  } else {
    $ks = $null
    try { $ks = Get-KernelState } catch { $ks = $null }
    if ($null -eq $ks) {
      Add-Note '(无法连接到内核 /status，内核可能没有启动)'
    } else {
      # 只看摘要，不写 /status 全文
      $stVal = Get-DiagProp $ks 'status' $null
      if ($null -eq $stVal) {
        $okVal = Get-DiagProp $ks 'ok' $null
        if ($null -ne $okVal) { $stVal = '运行中(ok=' + [string]$okVal + ')' }
      }
      Add-Field 'status' $stVal

      $modeVal = Get-DiagProp $ks 'mode' $null
      Add-Field 'mode' $modeVal

      $clashNode = Get-DiagProp $ks 'clash' $null
      if ($null -eq $clashNode) {
        Add-Field 'clash.enabled' '(无)'
      } else {
        Add-Field 'clash.enabled' (Get-DiagProp $clashNode 'enabled' $null)
        $cr = Get-DiagProp $clashNode 'reachable' $null
        if ($null -ne $cr) { Add-Field 'clash.reachable' $cr }
        $cg = Get-DiagProp $clashNode 'group' ''
        if ($cg) { Add-Field 'clash.group' $cg }
      }

      # egress 数量：优先 egressPool 数组，退回 egress 模式串里逗号分隔的条目数
      $egCount = 0
      $egSrc = ''
      $pool = Get-DiagProp $ks 'egressPool' $null
      if ($null -ne $pool) {
        $poolArr = @($pool)
        if ($poolArr.Count -gt 0 -or $null -ne $pool) { $egCount = $poolArr.Count; $egSrc = 'egressPool' }
      }
      if ($egSrc -eq '') {
        $eg = Get-DiagProp $ks 'egress' $null
        if ($eg -is [string]) {
          foreach ($pe in ([string]$eg -split ',')) { if ($pe.Trim().Length -gt 0) { $egCount++ } }
          $egSrc = 'egress'
          Add-Field 'egress 模式' ([string]$eg)
        } elseif ($eg) {
          try { $egCount = @($eg).Count } catch { $egCount = 0 }
          $egSrc = 'egress'
        }
      }
      if ($egSrc) { Add-Field 'egress 数量' ($egCount.ToString() + '  (来源 ' + $egSrc + ')') }
      else { Add-Field 'egress 数量' '(无)' }

      $th = Get-DiagProp $ks 'throttled' $null
      if ($null -ne $th) { Add-Field 'throttled' $th }
      $up = Get-DiagProp $ks 'uptimeSec' $null
      if ($null -ne $up) { Add-Field 'uptimeSec' $up }
    }
  }

  Write-Host '  [OK] 7 运行状态'
} catch {
  Add-Fail '本节' $_
  Write-Host ('  [x] 7 运行状态: ' + $_.Exception.Message) -ForegroundColor Red
}

# ================================================================== 8. 日志尾部
try {
  Add-Section 8 '日志尾部（各最后 30 行）'

  $logs = @('log.txt', 'kernel2.log')
  foreach ($logName in $logs) {
    $lp = Join-Path $script:KernelDir $logName
    Add-Line ''
    Add-Line ('  --- ' + $logName + ' ---')

    $lex = $false
    try { $lex = Test-Path -LiteralPath $lp } catch { $lex = $false }
    if (-not $lex) {
      Add-Note ('(文件不存在) [' + $lp + ']')
    } else {
      try {
        $tail = @(Get-Content -LiteralPath $lp -Tail 30 -Encoding UTF8 -ErrorAction Stop)
        if ($tail.Count -eq 0) {
          Add-Note '(文件为空)'
        } else {
          Add-Note ('共取到 ' + $tail.Count + ' 行  [' + $lp + ']')
          foreach ($ln in $tail) { Add-Line ('  | ' + [string]$ln) }
        }
      } catch {
        Add-Fail ($logName + ' 读取') $_
      }
    }
  }

  Write-Host '  [OK] 8 日志尾部'
} catch {
  Add-Fail '本节' $_
  Write-Host ('  [x] 8 日志尾部: ' + $_.Exception.Message) -ForegroundColor Red
}

# ================================================================== 收尾
Add-Line ''
Add-Line ('-' * 68)
Add-Line '报告结束'
Add-Line ('报告文件: ' + $reportPath)
Add-Line ('报告行数: ' + [string]$script:Lines.Count)
Add-Line ''

# ------------------------------------------------------------------ 写文件（UTF-8 with BOM）
$written = $false
$writeError = ''
try {
  if (-not (Test-Path -LiteralPath $reportDir)) {
    [void][System.IO.Directory]::CreateDirectory($reportDir)
  }
  $arr = [string[]]$script:Lines.ToArray()
  $enc = New-Object System.Text.UTF8Encoding($true)
  [System.IO.File]::WriteAllLines($reportPath, $arr, $enc)
  $written = $true
} catch {
  $writeError = $_.Exception.Message
}

if ($written) {
  $sizeTxt = ''
  try { $sizeTxt = Format-DiagSize (Get-Item -LiteralPath $reportPath -ErrorAction Stop).Length } catch { $sizeTxt = '' }
  if (Test-DiagCmd 'Write-Tier7Log') {
    try { Write-Tier7Log -Msg ('诊断报告已生成: ' + $reportPath) -Kind 'ok' } catch { }
  }
  Write-Host ''
  Write-Host '  [OK] 诊断报告已生成' -ForegroundColor Green
  Write-Host ('  路径: ' + $reportPath) -ForegroundColor White
  if ($sizeTxt) { Write-Host ('  大小: ' + $sizeTxt + '  行数: ' + [string]$script:Lines.Count) }

  # 弹框提示（非交互环境自动退化为控制台输出）
  $useDialog = -not $NoDialog
  if ($useDialog) {
    try {
      if (-not [System.Environment]::UserInteractive) { $useDialog = $false }
    } catch { $useDialog = $false }
  }
  if ($useDialog -and (Test-DiagCmd 'Show-Tier7Message')) {
    $msg = '诊断报告已生成：' + "`r`n" + "`r`n" + $reportPath + "`r`n" + "`r`n" + '口令与密钥已掩码为 ***。'
    try {
      [void](Show-Tier7Message -Text $msg -Title 'Tier7 诊断报告')
    } catch {
      Write-Host ('  (弹框不可用，路径见上)')
    }
  } else {
    if ($NoDialog) {
      Write-Host '  (已指定 -NoDialog，跳过弹框)'
    } else {
      Write-Host '  (非交互环境或弹框不可用，已退化为控制台输出)'
    }
  }
} else {
  Write-Host ''
  Write-Host '  [x] 诊断报告写入失败' -ForegroundColor Red
  Write-Host ('  路径: ' + $reportPath)
  Write-Host ('  原因: ' + $writeError)
  if (Test-DiagCmd 'Write-Tier7Log') {
    try { Write-Tier7Log -Msg ('诊断报告写入失败: ' + $writeError + ' -> ' + $reportPath) -Kind 'error' } catch { }
  }
}
