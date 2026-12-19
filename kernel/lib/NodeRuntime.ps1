# NodeRuntime.ps1 — 保证内核有可用的 node 运行时（仓库不带 node.exe）
# 顺序：kernel\node.exe → local.json 记录 → PATH 里的 node → 官方/镜像下载

function Test-NodeExe {
  param([string]$Path, [int]$TimeoutMs = 8000)
  if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $false }
  try {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Path
    $psi.Arguments = '-v'
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    if (-not $p.WaitForExit($TimeoutMs)) { try { $p.Kill() } catch { }; return $false }
    $out = $p.StandardOutput.ReadToEnd()
    return ($out -match '^v\d+\.')
  } catch { return $false }
}

function Get-NodeVersion {
  param([string]$Path)
  if (-not (Test-Path -LiteralPath $Path)) { return '' }
  try {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Path; $psi.Arguments = '-v'
    $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    if (-not $p.WaitForExit(8000)) { try { $p.Kill() } catch { }; return '' }
    return $p.StandardOutput.ReadToEnd().Trim()
  } catch { return '' }
}

function Get-Tier7NodeExe {
  $p = Join-Path $script:Tier7Kernel 'node.exe'
  if (Test-Path -LiteralPath $p) { return $p }
  $loc = Get-Tier7Local
  if ($loc.nodePath -and (Test-Path -LiteralPath $loc.nodePath)) { return $loc.nodePath }
  $cmd = Get-Command node.exe -ErrorAction SilentlyContinue
  if ($cmd -and $cmd.Source -and (Test-Path -LiteralPath $cmd.Source)) { return $cmd.Source }
  return $null
}

function Install-Tier7NodeRuntime {
  param([string]$From = '', [switch]$Force)

  $dest = Join-Path $script:Tier7Kernel 'node.exe'
  if (-not $Force -and (Test-Path -LiteralPath $dest) -and (Test-NodeExe -Path $dest)) {
    return @{ ok = $true; path = $dest; version = (Get-NodeVersion $dest); source = 'kernel\node.exe' }
  }

  # 1) 用户指定的来源
  if ($From) {
    if (-not (Test-Path -LiteralPath $From)) { return @{ ok = $false; path = ''; error = ('指定的 node 不存在：' + $From) } }
    try {
      Copy-Item -LiteralPath $From -Destination $dest -Force
      if (Test-NodeExe -Path $dest) { return @{ ok = $true; path = $dest; version = (Get-NodeVersion $dest); source = 'copy' } }
      return @{ ok = $false; path = ''; error = '复制后 node.exe 无法执行（可能是 ARM/其它架构）' }
    } catch { return @{ ok = $false; path = ''; error = ($_.Exception.Message) } }
  }

  # 2) 系统里已有 node
  $sys = Get-Command node.exe -ErrorAction SilentlyContinue
  if ($sys -and $sys.Source -and (Test-NodeExe -Path $sys.Source)) {
    try {
      Copy-Item -LiteralPath $sys.Source -Destination $dest -Force
      return @{ ok = $true; path = $dest; version = (Get-NodeVersion $dest); source = ('system:' + $sys.Source) }
    } catch { }
  }

  # 3) 下载
  $cfg = Get-Tier7Config
  if ($cfg.node -and $cfg.node.download -eq $false) { return @{ ok = $false; path = ''; error = '未启用自动下载' } }
  $ver = '22.14.0'
  if ($cfg.node -and $cfg.node.version) { $ver = [string]$cfg.node.version }
  $mirrors = @(
    ('https://npmmirror.com/mirrors/node/v{0}/node-v{0}-win-x64.zip' -f $ver),
    ('https://nodejs.org/dist/v{0}/node-v{0}-win-x64.zip' -f $ver)
  )
  if ($cfg.node -and $cfg.node.mirrors) { $mirrors = @($cfg.node.mirrors | ForEach-Object { $_ -f $ver }) }

  Enable-Tier7Tls12
  $tmpDir = Join-Path $env:TEMP ('tier7-node-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
  New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
  $zip = Join-Path $tmpDir 'node.zip'
  $lastErr = ''

  foreach ($u in $mirrors) {
    try {
      Write-Step ('下载 Node 运行时（约 30 MB）：' + $u)
      $got = $false
      try {
        $wc = New-Object System.Net.WebClient
        $wc.Headers.Add('User-Agent', 'Tier7-Init')
        $wc.DownloadFile($u, $zip)
        $got = $true
      } catch {
        Write-Tier7Log ('WebClient 下载失败，改用 Invoke-WebRequest：' + $_.Exception.Message) 'warn'
      }
      if (-not $got) {
        Invoke-WebRequest -Uri $u -OutFile $zip -UseBasicParsing -TimeoutSec 300 -ErrorAction Stop
      }
      if (-not (Test-Path -LiteralPath $zip) -or (Get-Item -LiteralPath $zip).Length -lt 5000000) { throw '下载文件不完整' }
      Write-Ok '下载完成，正在解压……'
      Expand-Archive -LiteralPath $zip -DestinationPath $tmpDir -Force -ErrorAction Stop
      $found = Get-ChildItem -LiteralPath $tmpDir -Recurse -Filter 'node.exe' -File -ErrorAction SilentlyContinue | Select-Object -First 1
      if (-not $found) { throw '压缩包里没有 node.exe' }
      Copy-Item -LiteralPath $found.FullName -Destination $dest -Force
      if (Test-NodeExe -Path $dest) {
        Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
        return @{ ok = $true; path = $dest; version = (Get-NodeVersion $dest); source = ('download:' + $u) }
      }
      throw '解压出来的 node.exe 无法执行'
    } catch {
      $lastErr = $_.Exception.Message
      Write-Warn ('这个源不行：' + $lastErr)
    }
  }

  Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
  return @{ ok = $false; path = ''; error = ('下载 Node 失败：' + $lastErr + '。可手动把 node.exe 放进 kernel 目录后重跑。') }
}
