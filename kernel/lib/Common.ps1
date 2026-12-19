# Common.ps1 — Tier7 公共库（被所有入口脚本 dot-source）
# 兼容 Windows PowerShell 5.1 / PowerShell 7
# 提供：路径、配置、本机状态、日志、控制台输出、端口、HTTP（短超时）

$script:Tier7LibDir = $PSScriptRoot
$script:Tier7Kernel = Split-Path -Parent $PSScriptRoot
$script:Tier7Root   = Split-Path -Parent $script:Tier7Kernel
$script:Tier7ConfigPath = Join-Path $script:Tier7Kernel 'config.json'
$script:Tier7LocalPath  = Join-Path $script:Tier7Kernel 'local.json'
$script:Tier7LogPath    = Join-Path $script:Tier7Kernel 'log.txt'

$script:Tier7Defaults = [ordered]@{
  version   = 1
  proxyPort = 28317
  egress    = 'direct,7897'
  node      = [ordered]@{ version = '22.14.0'; download = $true }
  cert      = [ordered]@{ dns = @('hsreplay.net', 'www.hsreplay.net', 'api.hsreplay.net'); years = 10 }
  clash     = [ordered]@{ groups_ignore = @('流量', '到期', '重置', 'DIRECT', 'REJECT') }
  hdt       = [ordered]@{ autoPatch = $true }
}

# ---------------------------------------------------------------- 基础工具
function Get-Tier7Stamp { (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }

function Write-Tier7Log {
  param([string]$Msg, [string]$Kind = 'info')
  try {
    $line = (Get-Tier7Stamp) + ' [' + $Kind + '] ' + $Msg
    Add-Content -LiteralPath $script:Tier7LogPath -Value $line -Encoding UTF8 -ErrorAction Stop
  } catch { }
}

function Write-Step { param([string]$Msg) Write-Host ('  * ' + $Msg) -ForegroundColor Cyan;  Write-Tier7Log $Msg 'step' }
function Write-Ok   { param([string]$Msg) Write-Host ('  [OK] ' + $Msg) -ForegroundColor Green; Write-Tier7Log $Msg 'ok' }
function Write-Warn { param([string]$Msg) Write-Host ('  [!] ' + $Msg) -ForegroundColor Yellow; Write-Tier7Log $Msg 'warn' }
function Write-Err  { param([string]$Msg) Write-Host ('  [x] ' + $Msg) -ForegroundColor Red;    Write-Tier7Log $Msg 'error' }
function Write-Info { param([string]$Msg) Write-Host ('  [i] ' + $Msg) -ForegroundColor DarkGray }

# ---------------------------------------------------------------- 配置 / 状态
function ConvertTo-Tier7Object {
  param($Value)
  # hashtable -> PSCustomObject（递归），便于统一属性访问
  if ($null -eq $Value) { return $null }
  if ($Value -is [System.Collections.IDictionary]) {
    $o = [pscustomobject]@{}
    foreach ($k in $Value.Keys) {
      $o | Add-Member -NotePropertyName $k -NotePropertyValue (ConvertTo-Tier7Object $Value[$k]) -Force
    }
    return $o
  }
  if ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string]) {
    return @($Value | ForEach-Object { ConvertTo-Tier7Object $_ })
  }
  return $Value
}

function Get-Tier7Config {
  $cfg = $null
  if (Test-Path -LiteralPath $script:Tier7ConfigPath) {
    try { $cfg = Get-Content -LiteralPath $script:Tier7ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $cfg = $null }
  }
  if (-not $cfg) { $cfg = ConvertTo-Tier7Object $script:Tier7Defaults }

  # 补全缺失字段（老版本 config.json 也能跑）
  $d = $script:Tier7Defaults
  $merged = [ordered]@{}
  foreach ($k in $d.Keys) {
    $v = $null
    if ($cfg.PSObject.Properties.Name -contains $k) { $v = $cfg.$k }
    if ($null -eq $v) { $v = $d[$k] }
    $merged[$k] = $v
  }
  foreach ($p in $cfg.PSObject.Properties) { if (-not $merged.Contains($p.Name)) { $merged[$p.Name] = $p.Value } }
  ConvertTo-Tier7Object $merged
}

function Get-Tier7Local {
  $empty = [ordered]@{
    schemaVersion = 1; initializedAt = ''; appVersion = ''
    proxyPort = 0; adminPort = 0; egress = ''; nodePath = ''
    cert = $null; clash = $null; hdt = $null
  }
  if (-not (Test-Path -LiteralPath $script:Tier7LocalPath)) { return ConvertTo-Tier7Object $empty }
  try {
    $o = Get-Content -LiteralPath $script:Tier7LocalPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $o) { return ConvertTo-Tier7Object $empty }
    return $o
  } catch { return ConvertTo-Tier7Object $empty }
}

function Save-Tier7Local {
  param($State)
  $json = $State | ConvertTo-Json -Depth 12
  $tmp  = $script:Tier7LocalPath + '.tmp'
  $utf8 = New-Object System.Text.UTF8Encoding($false)
  [System.IO.File]::WriteAllText($tmp, $json, $utf8)
  Move-Item -LiteralPath $tmp -Destination $script:Tier7LocalPath -Force
}

function Update-Tier7Local {
  param([hashtable]$Patch, [switch]$Remove)
  $cur = Get-Tier7Local
  $h = [ordered]@{}
  foreach ($p in $cur.PSObject.Properties) { $h[$p.Name] = $p.Value }
  foreach ($k in $Patch.Keys) {
    if ($Patch[$k] -is [hashtable] -or $Patch[$k] -is [System.Collections.IDictionary]) {
      $sub = [ordered]@{}
      $old = $h[$k]
      if ($old -and $old.PSObject) { foreach ($p in $old.PSObject.Properties) { $sub[$p.Name] = $p.Value } }
      foreach ($sk in $Patch[$k].Keys) { $sub[$sk] = $Patch[$k][$sk] }
      $h[$k] = ConvertTo-Tier7Object $sub
    } else {
      $h[$k] = $Patch[$k]
    }
  }
  if ($Remove) { foreach ($k in $Patch.Keys) { if ($h.Contains($k)) { $h.Remove($k) } } }
  $obj = ConvertTo-Tier7Object $h
  Save-Tier7Local -State $obj
  return $obj
}

# ---------------------------------------------------------------- 端口
function Test-PortListening {
  param([int]$Port, [string]$Address = '127.0.0.1')
  if ($Port -le 0) { return $false }
  try {
    $c = Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction Stop | Select-Object -First 1
    if ($c) { return $true }
  } catch { }
  # 很多受限环境（无管理员/沙箱/安全软件）下 Get-NetTCPConnection 会"拒绝访问"，
  # 返回空集合而不报错，所以再用 TCP 实连兜底。
  return (Test-TcpPort -Port $Port -Address $Address)
}

# 找监听端口的 PID（Get-NetTCPConnection 不可用时解析 netstat -ano）
function Get-ListenerPid {
  param([int]$Port)
  if ($Port -le 0) { return 0 }
  try {
    $c = Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction Stop | Select-Object -First 1
    if ($c -and $c.OwningProcess) { return [int]$c.OwningProcess }
  } catch { }
  try {
    $lines = @(netstat -ano -p TCP 2>$null)
    foreach ($l in $lines) {
      if ($l -notmatch ('[:.]' + $Port + '\s')) { continue }
      if ($l -notmatch 'LISTENING\s+(\d+)\s*$') { continue }
      return [int]$Matches[1]
    }
  } catch { }
  return 0
}

function Get-PortOwner {
  param([int]$Port)
  $pid0 = Get-ListenerPid -Port $Port
  if ($pid0 -le 0) { return $null }
  try {
    $p = Get-Process -Id $pid0 -ErrorAction SilentlyContinue
    if (-not $p) { return [pscustomobject]@{ Pid = $pid0; Name = '(未知进程)'; Path = '' } }
    $path = ''
    try { $path = $p.Path } catch { $path = '' }
    return [pscustomobject]@{ Pid = $p.Id; Name = $p.ProcessName; Path = $path }
  } catch { return [pscustomobject]@{ Pid = $pid0; Name = '(未知进程)'; Path = '' } }
}

function Get-FreePort {
  param([int]$Start = 28317, [int]$MaxTry = 50)
  for ($i = 0; $i -lt $MaxTry; $i++) {
    $p = $Start + $i
    if (-not (Test-PortListening -Port $p)) { return $p }
  }
  return $Start
}

# 真连一下判断端口是否在服务（比 Get-NetTCPConnection 可靠，也不依赖权限）
function Test-TcpPort {
  param([int]$Port, [string]$Address = '127.0.0.1', [int]$TimeoutMs = 800)
  if ($Port -le 0) { return $false }
  $c = New-Object System.Net.Sockets.TcpClient
  try {
    $iar = $c.BeginConnect($Address, $Port, $null, $null)
    if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs)) { return $false }
    $c.EndConnect($iar)
    return $c.Connected
  } catch { return $false } finally { try { $c.Close() } catch { } }
}

# 判断某端口是不是"我们自己的"内核在监听（读 /status 看结构）
function Test-Tier7KernelOn {
  param([int]$Port)
  if (-not (Test-PortListening -Port $Port)) { return $false }
  $r = Invoke-Tier7Http -Url ('http://127.0.0.1:' + ([int]$Port + 1) + '/status') -TimeoutMs 900
  if (-not $r.ok) { return $false }
  return ($r.body -match '"kernel"|"egress"|"clash"')
}

function Get-KernelState {
  param([int]$AdminPort = 0)
  if ($AdminPort -le 0) {
    $loc = Get-Tier7Local
    $AdminPort = [int]$loc.adminPort
    if ($AdminPort -le 0 -and [int]$loc.proxyPort -gt 0) { $AdminPort = [int]$loc.proxyPort + 1 }
    if ($AdminPort -le 0) { $AdminPort = 28318 }
  }
  $r = Invoke-Tier7Http -Url ('http://127.0.0.1:' + $AdminPort + '/status') -TimeoutMs 1200
  if (-not $r.ok) { return $null }
  try { return $r.body | ConvertFrom-Json } catch { return $null }
}

# ---------------------------------------------------------------- HTTP（短超时，直连不走系统代理）
function Invoke-Tier7Http {
  param(
    [string]$Url,
    [string]$Method = 'GET',
    [string]$Secret = '',
    [int]$TimeoutMs = 800,
    [string]$Body = '',
    [string]$ContentType = 'application/json'
  )
  $res = [pscustomobject]@{ ok = $false; status = 0; body = ''; error = '' }
  $req = $null
  try {
    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.Method = $Method
    $req.Timeout = $TimeoutMs
    $req.ReadWriteTimeout = $TimeoutMs
    $req.Proxy = $null
    $req.KeepAlive = $false
    if ($Secret) { $req.Headers.Add('Authorization', 'Bearer ' + $Secret) }
    if ($Body) {
      $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
      $req.ContentType = $ContentType
      $req.ContentLength = $bytes.Length
      $s = $req.GetRequestStream()
      $s.Write($bytes, 0, $bytes.Length)
      $s.Close()
    }
    $resp = $req.GetResponse()
    $sr = New-Object System.IO.StreamReader($resp.GetResponseStream())
    $res.body = $sr.ReadToEnd()
    $sr.Close(); $resp.Close()
    $res.status = [int]$resp.StatusCode
    $res.ok = ($res.status -ge 200 -and $res.status -lt 300)
  } catch [System.Net.WebException] {
    $we = $_.Exception
    if ($we.Response) { try { $res.status = [int]$we.Response.StatusCode } catch { } }
    $res.error = $we.Message
  } catch {
    $res.error = $_.Exception.Message
  } finally {
    if ($req) { try { $req.Abort() } catch { } }
  }
  return $res
}

function Enable-Tier7Tls12 {
  try {
    if ($PSVersionTable.PSVersion.Major -lt 6) {
      [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    }
  } catch { }
}

# ---------------------------------------------------------------- 杂项
function Get-Tier7NodePath {
  $loc = Get-Tier7Local
  if ($loc.nodePath -and (Test-Path -LiteralPath $loc.nodePath)) { return $loc.nodePath }
  $p = Join-Path $script:Tier7Kernel 'node.exe'
  if (Test-Path -LiteralPath $p) { return $p }
  return $null
}

function Show-Tier7Message {
  param([string]$Text, [string]$Title = 'Tier7')
  try {
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
    [System.Windows.Forms.MessageBox]::Show($Text, $Title, 'OK', 'Information') | Out-Null
    return $true
  } catch { Write-Host $Text; return $false }
}
