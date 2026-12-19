# Hdt.ps1 — Tier7 / Hearthstone Deck Tracker 定位与配置文件注入
# 兼容 Windows PowerShell 5.1（禁用 Get-CimInstance / ?? / 三元 / -AsHashtable）
# 本文件不主动 dot-source 别的库；由入口脚本先 dot-source Common.ps1 再 dot-source 本文件。
#
# 对外函数：
#   Find-HdtInstall                      -> 数组（可能为空），每项 @{ exe; config; dir; source }
#                                           调用时请用 @(Find-HdtInstall) 包裹以拿到数组
#   Test-HdtPatched [-ConfigPath]        -> bool（含 127.0.0.1:<local.proxyPort>）
#   Install-HdtProxy [-Force] [-ConfigPath] [-BackupDir] -> @{ fixed; already; failed; skipped; paths; backup; port; message }
#   Get-HdtStatus                        -> @{ found; running; config; patched }
# 内部辅助：Find-HdtExeInDir / Get-HdtProxyPort / Get-HdtFileEncoding / Get-HdtProcessPath
#
# 只改 HDT 的 exe.config（并留备份），不碰系统代理、不装任何东西。

if (-not $script:Tier7Kernel) {
  $script:Tier7Kernel = Split-Path -Parent $PSScriptRoot
  $script:Tier7Root   = Split-Path -Parent $script:Tier7Kernel
}

# ---------------------------------------------------------------- 内部辅助

function Get-HdtProxyPort {
  # 端口一律取自 local.json（缺省回落 config.json，再缺省 28317）
  $p = 0
  try {
    $loc = Get-Tier7Local
    if ($loc -and $loc.proxyPort) {
      $n = 0
      if ([int]::TryParse([string]$loc.proxyPort, [ref]$n)) { $p = $n }
    }
  } catch { $p = 0 }
  if ($p -le 0) {
    try {
      $cfg = Get-Tier7Config
      if ($cfg -and $cfg.proxyPort) {
        $n = 0
        if ([int]::TryParse([string]$cfg.proxyPort, [ref]$n)) { $p = $n }
      }
    } catch { $p = 0 }
  }
  if ($p -le 0) { $p = 28317 }
  return $p
}

function Get-HdtFileEncoding {
  # 保持原文件编码（BOM 探测），默认 UTF-8 无 BOM
  param([byte[]]$Bytes)
  try {
    if ($Bytes -and $Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) {
      return (New-Object System.Text.UTF8Encoding($true))
    }
    if ($Bytes -and $Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) {
      return (New-Object System.Text.UnicodeEncoding($false, $true))
    }
    if ($Bytes -and $Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFE -and $Bytes[1] -eq 0xFF) {
      return (New-Object System.Text.UnicodeEncoding($true, $true))
    }
  } catch { }
  return (New-Object System.Text.UTF8Encoding($false))
}

function Get-HdtProcessPath {
  # 取 HDT 进程的可执行路径；拿不到就返回空（wmic 失败静默降级）
  $out = New-Object System.Collections.ArrayList
  try {
    foreach ($p in @(Get-Process -ErrorAction SilentlyContinue)) {
      $pn = ''
      try { $pn = [string]$p.ProcessName } catch { $pn = '' }
      if (-not $pn) { continue }
      if ($pn -notmatch '(?i)hearthstonedecktracker|^hdt') { continue }
      $path = ''
      try { $path = [string]$p.Path } catch { $path = '' }
      if (-not $path) { try { $path = [string]$p.MainModule.FileName } catch { $path = '' } }
      if ($path) { [void]$out.Add($path) }
    }
  } catch { }

  if ($out.Count -eq 0) {
    # 退化为 wmic（Win10 常见可用；Win11 可能没有，失败直接放弃）
    try {
      $lines = @(& wmic process where "name='HearthstoneDeckTracker.exe'" get ExecutablePath /format:list 2>$null)
      foreach ($ln in $lines) {
        if ($ln -match '^\s*ExecutablePath=(.+)$') {
          $x = ([string]$matches[1]).Trim()
          if ($x -and (Test-Path -LiteralPath $x)) { [void]$out.Add($x) }
        }
      }
    } catch { }
  }
  return $out.ToArray()
}

function Find-HdtExeInDir {
  # 限定深度的广度优先查找 HearthstoneDeckTracker.exe / *.exe.config
  param([string]$Dir, [int]$MaxDepth = 3, [string]$Source = '')
  $out = New-Object System.Collections.ArrayList
  if (-not $Dir) { return $out.ToArray() }
  if (-not (Test-Path -LiteralPath $Dir)) { return $out.ToArray() }

  $queue = New-Object System.Collections.Queue
  $queue.Enqueue([pscustomobject]@{ Path = $Dir; Depth = 0 })
  $visited = 0

  while ($queue.Count -gt 0) {
    $node = $queue.Dequeue()
    $visited++
    if ($visited -gt 250) { break }          # 防御：极深/极大的目录直接收手，别拖慢启动

    $cur = [string]$node.Path
    $depth = [int]$node.Depth
    if (-not (Test-Path -LiteralPath $cur)) { continue }

    $exe = Join-Path $cur 'HearthstoneDeckTracker.exe'
    $cfg = $exe + '.config'
    if (Test-Path -LiteralPath $exe) {
      [void]$out.Add([pscustomobject]@{ exe = $exe; config = $cfg; dir = $cur; source = $Source })
    } else {
      if (Test-Path -LiteralPath $cfg) {
        [void]$out.Add([pscustomobject]@{ exe = ''; config = $cfg; dir = $cur; source = $Source })
      }
    }

    if ($depth -ge $MaxDepth) { continue }
    try {
      foreach ($sd in @(Get-ChildItem -LiteralPath $cur -Directory -ErrorAction SilentlyContinue)) {
        if ($sd.Name -match '^(\.|\$|node_modules|backup)') { continue }
        $queue.Enqueue([pscustomobject]@{ Path = $sd.FullName; Depth = ($depth + 1) })
      }
    } catch { }
  }
  return $out.ToArray()
}

# ---------------------------------------------------------------- 对外函数

function Find-HdtInstall {
  # 依次：运行进程 -> 卸载注册表 -> %LOCALAPPDATA%\HearthstoneDeckTracker(含 app-*) ->
  #       %LOCALAPPDATA%\Programs\HearthstoneDeckTracker -> Program Files -> 桌面 HDT -> 仓库上一级便携版
  # 找不到时返回空数组（不报错）。原版脱敏存档目录一律跳过（只读）。
  $items = New-Object System.Collections.ArrayList

  # 1) 运行中的进程
  foreach ($path in @(Get-HdtProcessPath)) {
    if (-not $path) { continue }
    [void]$items.Add([pscustomobject]@{
      exe = $path; config = ($path + '.config'); dir = (Split-Path -Parent $path); source = '进程'
    })
  }

  # 2) 卸载注册表项
  $regRoots = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
    'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
  )
  foreach ($rk in $regRoots) {
    $props = @()
    try { $props = @(Get-ItemProperty -Path $rk -ErrorAction SilentlyContinue) } catch { $props = @() }
    foreach ($pp in $props) {
      $dn = ''
      try { $dn = [string]$pp.DisplayName } catch { $dn = '' }
      if (-not $dn) { continue }
      if ($dn -notmatch '(?i)deck\s*tracker') { continue }

      $loc = ''
      try { $loc = [string]$pp.InstallLocation } catch { $loc = '' }
      if ($loc) {
        $loc = $loc.Trim().Trim('"')
        if ($loc -and (Test-Path -LiteralPath $loc)) {
          foreach ($it in @(Find-HdtExeInDir -Dir $loc -MaxDepth 2 -Source '注册表')) { [void]$items.Add($it) }
        }
      }

      $icon = ''
      try { $icon = [string]$pp.DisplayIcon } catch { $icon = '' }
      if ($icon) {
        $icon = $icon.Trim()
        if ($icon -match '^"([^"]+)"') { $icon = $matches[1] }
        elseif ($icon -match '^(.+?),-?\d+\s*$') { $icon = $matches[1] }
        $icon = $icon.Trim().Trim('"')
        if ($icon -match '(?i)\.exe$' -and (Test-Path -LiteralPath $icon)) {
          [void]$items.Add([pscustomobject]@{
            exe = $icon; config = ($icon + '.config'); dir = (Split-Path -Parent $icon); source = '注册表'
          })
        }
      }
    }
  }

  # 3) %LOCALAPPDATA%\HearthstoneDeckTracker（Squirrel 的 app-<版本> 子目录也要覆盖）
  if ($env:LOCALAPPDATA) {
    $root = Join-Path $env:LOCALAPPDATA 'HearthstoneDeckTracker'
    if (Test-Path -LiteralPath $root) {
      foreach ($it in @(Find-HdtExeInDir -Dir $root -MaxDepth 3 -Source 'LocalAppData')) { [void]$items.Add($it) }
    }
    # 4) %LOCALAPPDATA%\Programs\HearthstoneDeckTracker
    $progs = Join-Path $env:LOCALAPPDATA 'Programs\HearthstoneDeckTracker'
    if (Test-Path -LiteralPath $progs) {
      foreach ($it in @(Find-HdtExeInDir -Dir $progs -MaxDepth 3 -Source 'Programs')) { [void]$items.Add($it) }
    }
  }

  # 5) Program Files
  $pfDirs = New-Object System.Collections.ArrayList
  if ($env:ProgramFiles) { [void]$pfDirs.Add((Join-Path $env:ProgramFiles 'HearthstoneDeckTracker')) }
  $pf86 = ''
  try { $pf86 = [string]${env:ProgramFiles(x86)} } catch { $pf86 = '' }
  if ($pf86) { [void]$pfDirs.Add((Join-Path $pf86 'HearthstoneDeckTracker')) }
  foreach ($d in $pfDirs) {
    if (Test-Path -LiteralPath $d) {
      foreach ($it in @(Find-HdtExeInDir -Dir $d -MaxDepth 2 -Source 'ProgramFiles')) { [void]$items.Add($it) }
    }
  }

  # 6) 桌面 HDT 目录（含 OneDrive 桌面）
  $desk = New-Object System.Collections.ArrayList
  try {
    $d1 = [Environment]::GetFolderPath('Desktop')
    if ($d1) { [void]$desk.Add($d1) }
  } catch { }
  if ($env:USERPROFILE) {
    [void]$desk.Add((Join-Path $env:USERPROFILE 'Desktop'))
    [void]$desk.Add((Join-Path $env:USERPROFILE 'OneDrive\Desktop'))
    [void]$desk.Add((Join-Path $env:USERPROFILE 'OneDrive\桌面'))
  }
  foreach ($d in $desk) {
    if (-not $d -or -not (Test-Path -LiteralPath $d)) { continue }
    foreach ($n in @('HDT', 'HearthstoneDeckTracker', 'Hearthstone Deck Tracker')) {
      $sub = Join-Path $d $n
      if (Test-Path -LiteralPath $sub) {
        foreach ($it in @(Find-HdtExeInDir -Dir $sub -MaxDepth 3 -Source '桌面')) { [void]$items.Add($it) }
      }
    }
  }

  # 7) 仓库上一级的便携版（跳过原版脱敏存档：那边只读）
  try {
    $par = Split-Path -Parent $script:Tier7Root
    if ($par -and (Test-Path -LiteralPath $par)) {
      foreach ($sd in @(Get-ChildItem -LiteralPath $par -Directory -ErrorAction SilentlyContinue)) {
        if ($sd.FullName -match '原版|脱敏') { continue }
        if ($sd.Name -notmatch '(?i)hdt|deck|hearthstone') { continue }
        foreach ($it in @(Find-HdtExeInDir -Dir $sd.FullName -MaxDepth 2 -Source '便携版')) { [void]$items.Add($it) }
      }
    }
  } catch { }

  # 去重 + 过滤（配置路径为准；原版脱敏存档一律排除）
  $out = New-Object System.Collections.ArrayList
  $seen = @{}
  foreach ($it in $items) {
    $cfg = ''
    try { $cfg = [string]$it.config } catch { $cfg = '' }
    if (-not $cfg) { continue }
    if ($cfg -match '原版|脱敏') { continue }
    $key = $cfg.ToLower()
    try { $key = ([System.IO.Path]::GetFullPath($cfg)).ToLower() } catch { }
    if ($seen.ContainsKey($key)) { continue }
    $seen[$key] = $true
    [void]$out.Add($it)
  }
  return $out.ToArray()
}

function Test-HdtPatched {
  # 端口取自 local.json（Get-HdtProxyPort），不写死 28317
  param([string]$ConfigPath = '')

  if (-not $ConfigPath) {
    $list = @(Find-HdtInstall)
    if ($list.Count -gt 0) { $ConfigPath = [string]$list[0].config }
  }
  if (-not $ConfigPath) { return $false }
  if (-not (Test-Path -LiteralPath $ConfigPath)) { return $false }

  $text = ''
  try { $text = [System.IO.File]::ReadAllText($ConfigPath) } catch { return $false }
  if (-not $text) { return $false }
  if ($text -notmatch '(?i)proxyaddress') { return $false }

  $port = Get-HdtProxyPort
  $rx = '127\.0\.0\.1:' + [string]$port + '(?![0-9])'
  return [bool]($text -match $rx)
}

function Install-HdtProxy {
  # 已有 <system.net> 整段替换；否则插到 </configuration> 前。改前后都用 [xml] 校验，失败还原。
  param(
    [switch]$Force,
    [string]$ConfigPath = '',
    [string]$BackupDir = ''
  )

  $res = [pscustomobject]@{
    fixed = 0; already = 0; failed = 0; skipped = 0
    paths = @(); backup = ''; port = 0; message = ''
  }

  $port = Get-HdtProxyPort
  $res.port = $port

  # ---- 目标列表
  $targets = @()
  if ($ConfigPath) {
    $targets = @([pscustomobject]@{
      exe = ''; config = $ConfigPath; dir = (Split-Path -Parent $ConfigPath); source = '参数指定'
    })
  } else {
    $targets = @(Find-HdtInstall)
  }

  if ($targets.Count -eq 0) {
    $res.message = '未检测到 HDT（装好后再点一次"修复HDT配置"）'
    Write-Warn $res.message
    Write-Tier7Log $res.message 'warn'
    return $res
  }

  if (-not $BackupDir) { $BackupDir = Join-Path $script:Tier7Kernel 'backup' }

  $okPaths = New-Object System.Collections.ArrayList
  $lastBackup = ''

  foreach ($t in $targets) {
    $cfg = ''
    try { $cfg = [string]$t.config } catch { $cfg = '' }
    if (-not $cfg) { continue }

    if (-not (Test-Path -LiteralPath $cfg)) {
      $res.skipped++
      Write-Warn ('跳过（配置文件不存在）：' + $cfg)
      continue
    }

    # 已打过补丁 -> 幂等跳过（-Force 强制重写）
    if (-not $Force) {
      if (Test-HdtPatched -ConfigPath $cfg) {
        $res.already++
        [void]$okPaths.Add($cfg)
        Write-Ok ('已是打过补丁的状态：' + $cfg)
        continue
      }
    }

    try {
      $bytes = [System.IO.File]::ReadAllBytes($cfg)
      $enc = Get-HdtFileEncoding -Bytes $bytes
      $orig = ''
      try { $orig = $enc.GetString($bytes).TrimStart([char]0xFEFF) } catch { $orig = '' }
      if (-not $orig) {
        $res.failed++
        Write-Err ('读不到内容，未改动：' + $cfg)
        continue
      }

      # 改前校验
      $x1 = $null
      try { $x1 = [xml]$orig } catch { $x1 = $null }
      if (-not $x1) {
        $res.failed++
        Write-Err ('原文件不是合法 XML，未改动：' + $cfg)
        Write-Tier7Log ('HDT 配置不是合法 XML，跳过：' + $cfg) 'warn'
        continue
      }

      $nl = "`r`n"
      if ($orig -notmatch "`r`n" -and $orig -match "[`n]") { $nl = "`n" }

      $core = '<system.net>' + $nl +
              '    <defaultProxy useDefaultCredentials="false">' + $nl +
              '      <proxy proxyaddress="http://127.0.0.1:' + $port + '" bypassonlocal="false" />' + $nl +
              '    </defaultProxy>' + $nl +
              '  </system.net>'

      $rxNet = New-Object System.Text.RegularExpressions.Regex(
        '<system\.net(\s[^>]*)?>[\s\S]*?</system\.net\s*>',
        [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)

      $m = $rxNet.Match($orig)
      $patched = ''
      if ($m.Success) {
        $patched = $orig.Substring(0, $m.Index) + $core + $orig.Substring($m.Index + $m.Length)
      } else {
        $idx = $orig.LastIndexOf('</configuration>', [System.StringComparison]::OrdinalIgnoreCase)
        if ($idx -lt 0) {
          $res.failed++
          Write-Err ('找不到 </configuration>，未改动：' + $cfg)
          continue
        }
        $head = $orig.Substring(0, $idx)
        $tail = $orig.Substring($idx)
        if ($head.Length -gt 0 -and $head[$head.Length - 1] -ne "`n") { $head = $head + $nl }
        $patched = $head + '  ' + $core + $nl + $tail
      }

      # 改后校验（写盘前）
      $x2 = $null
      try { $x2 = [xml]$patched } catch { $x2 = $null }
      if (-not $x2) {
        $res.failed++
        Write-Err ('注入后 XML 非法，未写入：' + $cfg)
        Write-Tier7Log ('HDT 注入后 XML 非法，未写入：' + $cfg) 'error'
        continue
      }

      # ---- 备份：<config>.hdtbak（已存在不覆盖）+ backup\hdt-yyyyMMdd-HHmmss.config
      $bak1 = $cfg + '.hdtbak'
      if (-not (Test-Path -LiteralPath $bak1)) {
        try { Copy-Item -LiteralPath $cfg -Destination $bak1 -Force -ErrorAction Stop }
        catch { Write-Warn ('备份(.hdtbak)失败，继续：' + $_.Exception.Message) }
      }
      try {
        if (-not (Test-Path -LiteralPath $BackupDir)) {
          New-Item -ItemType Directory -Path $BackupDir -Force -ErrorAction Stop | Out-Null
        }
        $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
        $bak2 = Join-Path $BackupDir ('hdt-' + $stamp + '.config')
        $k = 1
        while (Test-Path -LiteralPath $bak2) {
          $bak2 = Join-Path $BackupDir ('hdt-' + $stamp + '-' + $k + '.config')
          $k++
        }
        Copy-Item -LiteralPath $cfg -Destination $bak2 -Force -ErrorAction Stop
        $lastBackup = $bak2
      } catch {
        Write-Warn ('备份(时间戳)失败，继续：' + $_.Exception.Message)
      }

      # ---- 写盘
      try { [System.IO.File]::WriteAllText($cfg, $patched, $enc) }
      catch {
        $res.failed++
        Write-Err ('写入失败：' + $cfg + ' -> ' + $_.Exception.Message)
        continue
      }

      # ---- 写盘后复验，不通过就还原
      $after = ''
      try { $after = [System.IO.File]::ReadAllText($cfg) } catch { $after = '' }
      $x3 = $null
      try { $x3 = [xml]$after } catch { $x3 = $null }
      $good = ($null -ne $x3) -and (Test-HdtPatched -ConfigPath $cfg)
      if (-not $good) {
        try { [System.IO.File]::WriteAllText($cfg, $orig, $enc) } catch { }
        $res.failed++
        Write-Err ('写后校验失败，已还原原文件：' + $cfg)
        Write-Tier7Log ('HDT 写后校验失败，已还原：' + $cfg) 'error'
        continue
      }

      $res.fixed++
      [void]$okPaths.Add($cfg)
      Write-Ok ('已注入 HDT 代理：' + $cfg)
      Write-Tier7Log ('HDT 代理注入成功 port=' + $port + ' file=' + $cfg) 'ok'
    } catch {
      $res.failed++
      Write-Err ('处理失败：' + $cfg + ' -> ' + $_.Exception.Message)
      Write-Tier7Log ('HDT 处理异常：' + $cfg + ' -> ' + $_.Exception.Message) 'error'
    }
  }

  $res.paths = @($okPaths)
  $res.backup = $lastBackup
  if (-not $res.message) {
    if ($res.fixed -gt 0) { $res.message = 'HDT 配置已修复' }
    elseif ($res.already -gt 0 -and $res.failed -eq 0) { $res.message = 'HDT 配置本来就是好的' }
    elseif ($res.failed -gt 0) { $res.message = 'HDT 配置修复失败（见上方提示）' }
    else { $res.message = '没有可处理的 HDT 配置' }
  }
  return $res
}

function Get-HdtStatus {
  # 汇总：是否装、是否在跑、配置文件、是否已打补丁
  $list = @(Find-HdtInstall)
  $found = ($list.Count -gt 0)

  $running = $false
  try {
    foreach ($p in @(Get-Process -ErrorAction SilentlyContinue)) {
      $pn = ''
      try { $pn = [string]$p.ProcessName } catch { $pn = '' }
      if ($pn -and $pn -match '(?i)hearthstonedecktracker|^hdt') { $running = $true; break }
    }
  } catch { $running = $false }

  $config = ''
  $patched = $false
  if ($found) {
    $config = [string]$list[0].config
    $patched = Test-HdtPatched -ConfigPath $config
  }

  return [pscustomobject]@{
    found   = $found
    running = $running
    config  = $config
    patched = $patched
  }
}
