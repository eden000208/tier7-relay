# Clash.ps1 — Tier7 / Clash Verge 探测与控制口（被入口脚本 dot-source，本文件不主动 dot-source 别的库）
# 兼容 Windows PowerShell 5.1（禁用 Get-CimInstance / ?? / 三元 / -AsHashtable）
#
# 对外函数（供 init.ps1 / open.ps1 / run.ps1 / diag.ps1 调用）：
#   Get-ClashRuntimeConfig              -> @{ found; api; secret; mixedPort; source }
#   Test-ClashApi -Api -Secret          -> bool（GET /version，800ms）
#   Get-ClashSelectorGroup -Api -Secret -> 组名或 ''
#   Initialize-Clash [-Quiet]           -> @{ found; ok; api; secret; group; mixedPort; exe; source; note }
#   Find-ClashExe                       -> exe 路径或 $null
#   Start-ClashIfNeeded [-WaitSec 12]   -> bool
# 内部辅助：Get-ClashConfigPaths / Read-ClashYaml / Get-YamlScalar / ConvertTo-ClashApiUrl
#           Get-ClashIgnoreWords / Get-ClashCandidatePorts
#
# 说明：本文件只读 yaml、只发 GET 探测，不改 Clash 的任何配置。

# 若 Common.ps1 未先 dot-source，自己兜底算出 kernel 路径（正常流程不会走到这里）
if (-not $script:Tier7Kernel) {
  $script:Tier7Kernel = Split-Path -Parent $PSScriptRoot
  $script:Tier7Root   = Split-Path -Parent $script:Tier7Kernel
}

# ---------------------------------------------------------------- 内部辅助

function Get-ClashCandidatePorts {
  # 实测本机 9097；其余为常见 mihomo / Clash 内核默认口
  return @(9097, 9090, 9091, 9093, 6170, 9092)
}

function Get-ClashIgnoreWords {
  $words = New-Object System.Collections.ArrayList
  foreach ($w in @('流量', '到期', '重置', 'DIRECT', 'REJECT')) { [void]$words.Add($w) }
  try {
    $cfg = Get-Tier7Config
    if ($cfg -and $cfg.clash -and $cfg.clash.groups_ignore) {
      foreach ($w in @($cfg.clash.groups_ignore)) {
        if (-not $w) { continue }
        $s = [string]$w
        if ($words -notcontains $s) { [void]$words.Add($s) }
      }
    }
  } catch { }
  return $words.ToArray()
}

function Get-ClashConfigPaths {
  # 按优先级返回候选 yaml 路径（不保证存在）
  $list = New-Object System.Collections.ArrayList
  $appdata  = $env:APPDATA
  $localapp = $env:LOCALAPPDATA
  $userprof = $env:USERPROFILE

  if ($appdata) {
    [void]$list.Add((Join-Path $appdata 'io.github.clash-verge-rev.clash-verge-rev\clash-verge.yaml'))
    [void]$list.Add((Join-Path $appdata 'io.github.clash-verge-rev.clash-verge-rev\config.yaml'))
    [void]$list.Add((Join-Path $appdata 'clash-verge\clash-verge.yaml'))
    [void]$list.Add((Join-Path $appdata 'clash-verge\config.yaml'))
    [void]$list.Add((Join-Path $appdata 'io.github.clash-verge-rev.clash-verge\clash-verge.yaml'))
  }
  if ($userprof) {
    [void]$list.Add((Join-Path $userprof '.config\clash\config.yaml'))
    [void]$list.Add((Join-Path $userprof '.config\clash\clash.yaml'))
    [void]$list.Add((Join-Path $userprof '.config\mihomo\config.yaml'))
  }
  if ($localapp) {
    [void]$list.Add((Join-Path $localapp 'Programs\Clash Verge\clash-verge.yaml'))
    [void]$list.Add((Join-Path $localapp 'Programs\Clash Verge\resources\clash-verge.yaml'))
    [void]$list.Add((Join-Path $localapp 'Programs\clash-verge\config.yaml'))
  }

  # 兜底：%APPDATA% 下名字含 clash 的目录（只扫一层，避免慢）
  if ($appdata -and (Test-Path -LiteralPath $appdata)) {
    try {
      foreach ($d in @(Get-ChildItem -LiteralPath $appdata -Directory -ErrorAction SilentlyContinue)) {
        if ($d.Name -notmatch '(?i)clash|mihomo') { continue }
        [void]$list.Add((Join-Path $d.FullName 'clash-verge.yaml'))
        [void]$list.Add((Join-Path $d.FullName 'config.yaml'))
      }
    } catch { }
  }

  $out = New-Object System.Collections.ArrayList
  foreach ($p in $list) {
    if (-not $p) { continue }
    if ($out -contains $p) { continue }
    [void]$out.Add($p)
  }
  return $out.ToArray()
}

function Get-YamlScalar {
  # 剥掉 yaml 引号与行尾注释：'abc' / "abc" / abc   ->  abc
  param([string]$Text)
  if (-not $Text) { return '' }
  $t = $Text.Trim()
  if ($t.Length -eq 0) { return '' }
  if ($t.StartsWith("'")) {
    $i = $t.IndexOf("'", 1)
    if ($i -gt 0) { return $t.Substring(1, $i - 1) }
    return $t.Substring(1)
  }
  if ($t.StartsWith('"')) {
    $i = $t.IndexOf('"', 1)
    if ($i -gt 0) { return $t.Substring(1, $i - 1) }
    return $t.Substring(1)
  }
  $j = $t.IndexOf(' #')
  if ($j -ge 0) { $t = $t.Substring(0, $j) }
  return $t.Trim()
}

function ConvertTo-ClashApiUrl {
  # 127.0.0.1:9097 / :9097 / 0.0.0.0:9097 / http://... -> http://host:port
  param([string]$Raw)
  $v = Get-YamlScalar $Raw
  if (-not $v) { return '' }
  if ($v -match '^(?i)https?://') { return $v.TrimEnd('/') }
  if ($v -match '^:(\d+)$') { return 'http://127.0.0.1:' + $matches[1] }
  if ($v -match '^(\d{1,3}(?:\.\d{1,3}){3}):(\d+)$') {
    $host_ = $matches[1]
    if ($host_ -eq '0.0.0.0' -or $host_ -eq '::' -or $host_ -eq '*') { $host_ = '127.0.0.1' }
    return 'http://' + $host_ + ':' + $matches[2]
  }
  if ($v -match '^\[::1?\]:(\d+)$') { return 'http://127.0.0.1:' + $matches[1] }
  if ($v -match '^localhost:(\d+)$') { return 'http://127.0.0.1:' + $matches[1] }
  return 'http://' + $v.TrimEnd('/')
}

function Read-ClashYaml {
  # 读单个 yaml，返回 @{ found; path; controller; secret; mixedPort }
  param([string]$Path)
  $r = [pscustomobject]@{ found = $false; path = [string]$Path; controller = ''; secret = ''; mixedPort = 0 }

  if (-not $Path) { return $r }
  if (-not (Test-Path -LiteralPath $Path)) { return $r }

  $raw = ''
  try { $raw = [System.IO.File]::ReadAllText($Path) } catch { return $r }
  if (-not $raw) { return $r }

  $r.found = $true
  $ctrl = ''
  $sec  = ''
  $mp   = 0
  $port = 0

  foreach ($ln in ($raw -split "`r?`n")) {
    if ($ln -match '^\s*#' ) { continue }
    if (-not $ctrl -and $ln -match '^\s*external-controller\s*:\s*(.*)$') { $ctrl = $matches[1]; continue }
    if (-not $sec  -and $ln -match '^\s*secret\s*:\s*(.*)$')            { $sec  = $matches[1]; continue }
    if ($mp -le 0 -and $ln -match '^\s*mixed-port\s*:\s*(.*)$') {
      $v = Get-YamlScalar $matches[1]
      $n = 0
      if ([int]::TryParse($v, [ref]$n)) { $mp = $n }
      continue
    }
    if ($port -le 0 -and $ln -match '^\s*port\s*:\s*(.*)$') {
      $v = Get-YamlScalar $matches[1]
      $n = 0
      if ([int]::TryParse($v, [ref]$n)) { $port = $n }
      continue
    }
  }

  $r.controller = [string]$ctrl
  $r.secret     = Get-YamlScalar $sec
  if ($mp -gt 0) { $r.mixedPort = $mp } else { $r.mixedPort = $port }
  return $r
}

# ---------------------------------------------------------------- 对外函数

function Get-ClashRuntimeConfig {
  # 找第一个存在的候选 yaml 并解析；返回 @{ found; api; secret; mixedPort; source }
  $defApi = 'http://127.0.0.1:9097'
  foreach ($p in @(Get-ClashConfigPaths)) {
    $y = Read-ClashYaml -Path $p
    if (-not $y.found) { continue }
    $api = ConvertTo-ClashApiUrl $y.controller
    if (-not $api) { $api = $defApi }
    $mp = 0
    try { $mp = [int]$y.mixedPort } catch { $mp = 0 }
    return [pscustomobject]@{
      found     = $true
      api       = $api
      secret    = [string]$y.secret
      mixedPort = $mp
      source    = [string]$p
    }
  }
  return [pscustomobject]@{
    found     = $false
    api       = $defApi
    secret    = ''
    mixedPort = 0
    source    = ''
  }
}

function Test-ClashApi {
  # GET /version，200 即通；任何异常都当 false
  param([string]$Api, [string]$Secret = '', [int]$TimeoutMs = 800)
  if (-not $Api) { return $false }
  if ($TimeoutMs -le 0) { $TimeoutMs = 800 }
  try {
    $url = ([string]$Api).TrimEnd('/') + '/version'
    $r = Invoke-Tier7Http -Url $url -Secret ([string]$Secret) -TimeoutMs $TimeoutMs
    return [bool]($r.ok -and [int]$r.status -eq 200)
  } catch { return $false }
}

function Get-ClashSelectorGroup {
  # 从 /proxies 里挑 type=Selector 且 all 最多、名字不含忽略词的组
  param([string]$Api, [string]$Secret = '')
  if (-not $Api) { return '' }
  $r = $null
  try { $r = Invoke-Tier7Http -Url (([string]$Api).TrimEnd('/') + '/proxies') -Secret ([string]$Secret) -TimeoutMs 1500 } catch { return '' }
  if (-not $r -or -not $r.ok) { return '' }
  $obj = $null
  try { $obj = $r.body | ConvertFrom-Json } catch { return '' }
  if (-not $obj) { return '' }
  $proxies = $null
  try { $proxies = $obj.proxies } catch { $proxies = $null }
  if (-not $proxies) { return '' }

  $ignore = @(Get-ClashIgnoreWords)
  $best = ''
  $bestCount = -1

  foreach ($p in $proxies.PSObject.Properties) {
    $name = [string]$p.Name
    if (-not $name) { continue }
    $v = $p.Value
    if (-not $v) { continue }

    $type = ''
    try { $type = [string]$v.type } catch { $type = '' }
    if ($type -ne 'Selector') { continue }

    $all = @()
    try { $all = @($v.all) } catch { $all = @() }
    $cnt = 0
    foreach ($a in $all) { if ($a) { $cnt++ } }
    if ($cnt -le 0) { continue }

    $skip = $false
    foreach ($w in $ignore) {
      if (-not $w) { continue }
      if ($name -match [regex]::Escape([string]$w)) { $skip = $true; break }
    }
    if ($skip) { continue }

    if ($cnt -gt $bestCount) { $bestCount = $cnt; $best = $name }
  }
  return $best
}

function Find-ClashExe {
  # 进程 -> 常见安装路径 -> %LOCALAPPDATA%\Programs -> 开始菜单快捷方式
  $cand = New-Object System.Collections.ArrayList

  # 1) 运行中的进程（不用 Get-CimInstance）
  try {
    foreach ($p in @(Get-Process -ErrorAction SilentlyContinue)) {
      $pn = ''
      try { $pn = [string]$p.ProcessName } catch { $pn = '' }
      if (-not $pn) { continue }
      if ($pn -notmatch '(?i)clash') { continue }
      if ($pn -match '(?i)service|uninst|updater|core|mihomo') { continue }
      $path = ''
      try { $path = [string]$p.Path } catch { $path = '' }
      if (-not $path) { try { $path = [string]$p.MainModule.FileName } catch { $path = '' } }
      if ($path) { [void]$cand.Add($path) }
    }
  } catch { }

  # 2) 常见安装路径
  $names = @('clash-verge.exe', 'Clash Verge.exe', 'ClashVerge.exe', 'clash verge.exe')
  $dirs = New-Object System.Collections.ArrayList
  if ($env:LOCALAPPDATA) {
    [void]$dirs.Add((Join-Path $env:LOCALAPPDATA 'Programs\Clash Verge'))
    [void]$dirs.Add((Join-Path $env:LOCALAPPDATA 'Programs\clash-verge'))
    [void]$dirs.Add((Join-Path $env:LOCALAPPDATA 'Clash Verge'))
    [void]$dirs.Add((Join-Path $env:LOCALAPPDATA 'ClashVerge'))
  }
  if ($env:ProgramFiles) { [void]$dirs.Add((Join-Path $env:ProgramFiles 'Clash Verge')) }
  $pf86 = ''
  try { $pf86 = [string]${env:ProgramFiles(x86)} } catch { $pf86 = '' }
  if ($pf86) { [void]$dirs.Add((Join-Path $pf86 'Clash Verge')) }
  foreach ($d in $dirs) {
    foreach ($n in $names) {
      $f = Join-Path $d $n
      if (Test-Path -LiteralPath $f) { [void]$cand.Add($f) }
    }
  }

  # 3) %LOCALAPPDATA%\Programs 下名字含 clash 的子目录
  if ($env:LOCALAPPDATA) {
    $progs = Join-Path $env:LOCALAPPDATA 'Programs'
    if (Test-Path -LiteralPath $progs) {
      try {
        foreach ($d in @(Get-ChildItem -LiteralPath $progs -Directory -ErrorAction SilentlyContinue)) {
          if ($d.Name -notmatch '(?i)clash') { continue }
          try {
            foreach ($f in @(Get-ChildItem -LiteralPath $d.FullName -Filter '*.exe' -File -ErrorAction SilentlyContinue)) {
              if ($f.Name -match '(?i)^clash' -and $f.Name -notmatch '(?i)service|uninst|updater') {
                [void]$cand.Add($f.FullName)
              }
            }
          } catch { }
        }
      } catch { }
    }
  }

  # 4) 开始菜单快捷方式（WScript.Shell 解析 .lnk；失败静默）
  $startMenus = New-Object System.Collections.ArrayList
  if ($env:APPDATA)   { [void]$startMenus.Add((Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs')) }
  if ($env:ProgramData) { [void]$startMenus.Add((Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs')) }
  $ws = $null
  try { $ws = New-Object -ComObject WScript.Shell } catch { $ws = $null }
  if ($ws) {
    foreach ($sm in $startMenus) {
      if (-not (Test-Path -LiteralPath $sm)) { continue }
      try {
        foreach ($lnk in @(Get-ChildItem -LiteralPath $sm -Recurse -Filter '*.lnk' -ErrorAction SilentlyContinue)) {
          if ($lnk.Name -notmatch '(?i)clash') { continue }
          try {
            $sc = $ws.CreateShortcut($lnk.FullName)
            $t = [string]$sc.TargetPath
            if ($t -and (Test-Path -LiteralPath $t)) { [void]$cand.Add($t) }
          } catch { }
        }
      } catch { }
    }
  }

  foreach ($c in $cand) {
    if (-not $c) { continue }
    $s = ([string]$c).Trim().Trim('"')
    if ($s -and (Test-Path -LiteralPath $s)) { return $s }
  }
  return $null
}

function Start-ClashIfNeeded {
  # 控制口通了就直接返回；否则尝试启动 Clash 并等控制口出现
  param([int]$WaitSec = 12)
  $c = $null
  try { $c = Get-ClashRuntimeConfig } catch { $c = $null }
  $api = ''
  $secret = ''
  if ($c) { $api = [string]$c.api; $secret = [string]$c.secret }

  if (Test-ClashApi -Api $api -Secret $secret) {
    Write-Info ('Clash 控制口已就绪：' + $api)
    return $true
  }

  $exe = Find-ClashExe
  if (-not $exe) {
    Write-Warn '未检测到 Clash Verge，稍后可手动启动'
    return $false
  }

  Write-Step ('启动 Clash：' + $exe)
  try {
    Start-Process -FilePath $exe -ErrorAction Stop
  } catch {
    Write-Warn ('启动 Clash 失败：' + $_.Exception.Message)
    return $false
  }

  if ($WaitSec -lt 3) { $WaitSec = 3 }
  $deadline = (Get-Date).AddSeconds($WaitSec)
  while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 800
    foreach ($p in @(Get-ClashCandidatePorts)) {
      $u = 'http://127.0.0.1:' + $p
      if (Test-ClashApi -Api $u -Secret $secret) { Write-Ok ('Clash 控制口就绪：' + $u); return $true }
      if ($secret -ne '' -and (Test-ClashApi -Api $u -Secret '')) { Write-Ok ('Clash 控制口就绪（无密钥）：' + $u); return $true }
    }
    if (Test-ClashApi -Api $api -Secret $secret) { Write-Ok ('Clash 控制口就绪：' + $api); return $true }
  }
  Write-Warn 'Clash 已启动，但控制口还没通（稍后自动重试）'
  return $false
}

function Initialize-Clash {
  # 探测 yaml + 控制口 + 节点组，写 kernel\clash.json 并更新 local.json 的 clash 节点
  param([switch]$Quiet)

  $res = [pscustomobject]@{
    found = $false; ok = $false
    api = 'http://127.0.0.1:9097'; secret = ''
    group = ''; mixedPort = 0; exe = $null; source = ''; note = ''
  }

  try {
    $y = Get-ClashRuntimeConfig
    $api    = [string]$y.api
    $secret = [string]$y.secret
    $mp     = 0
    try { $mp = [int]$y.mixedPort } catch { $mp = 0 }

    $res.found     = [bool]$y.found
    $res.source    = [string]$y.source
    $res.mixedPort = $mp

    $exe = $null
    try { $exe = Find-ClashExe } catch { $exe = $null }
    $res.exe = $exe

    if (-not $Quiet) {
      if ($y.found) { Write-Step ('Clash 配置：' + $y.source) }
      else { Write-Warn '未找到 Clash 配置文件（可后装 Clash Verge）' }
      if ($exe) { Write-Info ('Clash 程序：' + $exe) }
    }

    # ---- 控制口探测：先 yaml 里的地址，再候选端口；每个地址先试 yaml 密钥，再试空密钥
    $tries = New-Object System.Collections.ArrayList
    if ($api) { [void]$tries.Add($api) }
    foreach ($p in @(Get-ClashCandidatePorts)) {
      $u = 'http://127.0.0.1:' + $p
      if ($tries -notcontains $u) { [void]$tries.Add($u) }
    }

    $ok = $false
    foreach ($u in $tries) {
      if (Test-ClashApi -Api $u -Secret $secret) { $api = $u; $ok = $true; break }
      if ($secret -ne '' -and (Test-ClashApi -Api $u -Secret '')) { $api = $u; $secret = ''; $ok = $true; break }
    }

    $group = ''
    $note = ''
    if ($ok) {
      $group = Get-ClashSelectorGroup -Api $api -Secret $secret
      if ($group) {
        if (-not $Quiet) { Write-Ok ('Clash 控制口：' + $api + '，节点组：' + $group) }
      } else {
        $note = '控制口已通，但没取到可用的节点组'
        if (-not $Quiet) { Write-Warn $note }
      }
      # 混合口 yaml 里拿不到时，退而取 config.json 的 egress 第二段（原版约定 direct,7897）
      if ($mp -le 0) {
        try {
          $cfg = Get-Tier7Config
          if ($cfg -and $cfg.egress) {
            $parts = ([string]$cfg.egress) -split ','
            if (@($parts).Count -ge 2) {
              $n = 0
              if ([int]::TryParse(([string]$parts[1]).Trim(), [ref]$n)) { $mp = $n }
            }
          }
        } catch { $mp = 0 }
      }
    } else {
      $note = '控制口未连通，已写入候选值（proxy.js 会自动重试）'
      if (-not $Quiet) { Write-Warn $note }
    }

    $res.ok = [bool]$ok
    $res.api = $api
    $res.secret = $secret
    $res.group = $group
    $res.mixedPort = $mp
    $res.note = $note

    # ---- 写 kernel\clash.json（proxy.js 只读 api/secret/group，多字段无害）
    $clashJson = Join-Path $script:Tier7Kernel 'clash.json'
    try {
      $payload = [ordered]@{
        api       = [string]$api
        secret    = [string]$secret
        group     = [string]$group
        mixedPort = [int]$mp
      }
      $json = $payload | ConvertTo-Json -Depth 4
      $utf8 = New-Object System.Text.UTF8Encoding($false)
      [System.IO.File]::WriteAllText($clashJson, $json, $utf8)
      if (-not $Quiet) { Write-Info ('已写入 ' + $clashJson) }
    } catch {
      if (-not $Quiet) { Write-Warn ('写 clash.json 失败：' + $_.Exception.Message) }
      Write-Tier7Log ('写 clash.json 失败：' + $_.Exception.Message) 'warn'
    }

    # ---- 更新 local.json 的 clash 节点
    try {
      $stamp = ''
      try { $stamp = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK') } catch { $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }
      $patch = @{
        clash = @{
          found     = [bool]$y.found
          exe       = [string]$exe
          api       = [string]$api
          secret    = [string]$secret
          group     = [string]$group
          mixedPort = [int]$mp
          source    = [string]$y.source
          checkedAt = $stamp
        }
      }
      Update-Tier7Local -Patch $patch | Out-Null
    } catch {
      if (-not $Quiet) { Write-Warn ('写 local.json 失败：' + $_.Exception.Message) }
      Write-Tier7Log ('更新 local.json(clash) 失败：' + $_.Exception.Message) 'warn'
    }

    return $res
  } catch {
    # 兜底：任何意外都不向上抛
    $res.ok = $false
    $res.note = '探测异常：' + $_.Exception.Message
    if (-not $Quiet) { Write-Warn $res.note }
    Write-Tier7Log ('Initialize-Clash 异常：' + $_.Exception.Message) 'error'
    return $res
  }
}
