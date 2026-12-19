# Cert.ps1 — 在本机自动生成 TLS 证书（pfx + 随机口令）并信任到「当前用户」根存储
# 关键点：
#   * 口令用加密随机数生成，只存 kernel\local.json，永不写进仓库
#   * 自签证书 CN/SAN 覆盖 proxy.js 的 MITM 域名（hsreplay.net / www / api）
#   * 装进 Cert:\CurrentUser\Root 即可让 HDT（.NET）信任，不需要管理员
#   * 任何一步失败都要能回退到「生成失败但仓库没被写坏」的状态

function New-Tier7Password {
  $bytes = New-Object byte[] 16
  $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
  $rng.GetBytes($bytes)
  ($bytes | ForEach-Object { $_.ToString('x2') }) -join ''
}

function Get-Tier7CertDns {
  $cfg = Get-Tier7Config
  $dns = @('hsreplay.net', 'www.hsreplay.net', 'api.hsreplay.net')
  if ($cfg.cert -and $cfg.cert.dns) { $dns = @($cfg.cert.dns) }
  return $dns
}

function Get-Tier7CertYears {
  $cfg = Get-Tier7Config
  if ($cfg.cert -and [int]$cfg.cert.years -gt 0) { return [int]$cfg.cert.years }
  return 10
}

# 用口令打开 pfx；成功返回 X509Certificate2，失败返回 $null
# 注意：优先用 EphemeralKeySet —— 只做校验/导出公钥时不需要往用户密钥目录写文件，
# 受限环境（以及不想留密钥容器）下更稳；不行再退回默认。
function Open-Tier7Pfx {
  param([string]$Path, [string]$Pass)
  if (-not $Pass) { return $null }
  if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
  foreach ($flags in @('EphemeralKeySet', 'Exportable,PersistKeySet', 'DefaultKeySet')) {
    try {
      $c = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2(
        $Path, $Pass, [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]$flags)
      if ($c.HasPrivateKey) { return $c }
    } catch { }
  }
  return $null
}

function Test-Tier7CertTrusted {
  param([string]$Thumbprint)
  if (-not $Thumbprint) { return $false }
  try {
    $f = Get-ChildItem -Path 'Cert:\CurrentUser\Root' -ErrorAction Stop | Where-Object { $_.Thumbprint -eq $Thumbprint }
    return [bool]$f
  } catch { return $false }
}

function Install-Tier7CertTrust {
  param([System.Security.Cryptography.X509Certificates.X509Certificate2]$Cert)
  if (-not $Cert) { return $false }
  if (Test-Tier7CertTrusted -Thumbprint $Cert.Thumbprint) { return $true }
  $tmp = Join-Path $env:TEMP ('tier7-' + $Cert.Thumbprint + '.cer')
  try {
    $raw = $Cert.Export('Cert')
    [System.IO.File]::WriteAllBytes($tmp, $raw)
    try {
      Import-Certificate -FilePath $tmp -CertStoreLocation 'Cert:\CurrentUser\Root' -ErrorAction Stop | Out-Null
    } catch {
      $store = New-Object System.Security.Cryptography.X509Certificates.X509Store('Root', 'CurrentUser')
      $store.Open('ReadWrite')
      $store.Add((New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($tmp)))
      $store.Close()
    }
    return (Test-Tier7CertTrusted -Thumbprint $Cert.Thumbprint)
  } catch {
    Write-Tier7Log ('导入受信任根失败：' + $_.Exception.Message) 'error'
    return $false
  } finally {
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
  }
}

# 生成证书（New-SelfSignedCertificate 优先，失败则用 .NET CertificateRequest）
function New-Tier7CertObject {
  param([string[]]$Dns, [int]$Years = 10, [string]$Pass, [switch]$SkipStore)
  $now = Get-Date
  $notBefore = $now.AddDays(-1)
  $notAfter  = $now.AddYears($Years)
  $pfxPass   = $Pass

  # --- 方式 A：PKI 模块（Win10/11 自带）
  #     注意：这条路会把证书写进「当前用户\个人」存储；测试/无痕模式用 -SkipStore 跳过
  if (-not $SkipStore -and (Get-Command New-SelfSignedCertificate -ErrorAction SilentlyContinue)) {
    try {
      $c = New-SelfSignedCertificate `
        -DnsName $Dns `
        -CertStoreLocation 'Cert:\CurrentUser\My' `
        -FriendlyName 'Tier7 Local (hsreplay.net)' `
        -NotBefore $notBefore -NotAfter $notAfter `
        -KeyExportPolicy Exportable `
        -KeyLength 2048 -KeyAlgorithm RSA -HashAlgorithm SHA256 `
        -KeyUsage DigitalSignature, KeyEncipherment `
        -TextExtension @('2.5.29.37={text}1.3.6.1.5.5.7.3.1') `
        -ErrorAction Stop
      if ($c) { return @{ cert = $c; method = 'New-SelfSignedCertificate'; pass = $pfxPass } }
    } catch {
      Write-Tier7Log ('New-SelfSignedCertificate 失败，改用 .NET：' + $_.Exception.Message) 'warn'
    }
  }

  # --- 方式 B：.NET CertificateRequest（需要 .NET 4.7.2+）
  try {
    $rsa = New-Object System.Security.Cryptography.RSACng
    $rsa.KeySize = 2048
    $hash = [System.Security.Cryptography.HashAlgorithmName]::SHA256
    $pad  = [System.Security.Cryptography.RSASignaturePadding]::Pkcs1
    $req = New-Object System.Security.Cryptography.X509Certificates.CertificateRequest -ArgumentList @(('CN=' + $Dns[0]), $rsa, $hash, $pad)

    $san = New-Object System.Security.Cryptography.X509Certificates.SubjectAlternativeNameBuilder
    foreach ($d in $Dns) { $san.AddDnsName($d) }
    $req.CertificateExtensions.Add($san.Build())

    $oid = New-Object System.Security.Cryptography.OidCollection
    [void]$oid.Add((New-Object System.Security.Cryptography.Oid('1.3.6.1.5.5.7.3.1')))
    $req.CertificateExtensions.Add((New-Object System.Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension($oid, $false)))
    $req.CertificateExtensions.Add((New-Object System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension($false, $false, 0, $true)))
    $req.CertificateExtensions.Add((New-Object System.Security.Cryptography.X509Certificates.X509KeyUsageExtension(
      ([System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]'DigitalSignature, KeyEncipherment'), $true)))

    $cert = $req.CreateSelfSigned($notBefore, $notAfter)
    # 落进 My 存储，方便用户以后在 certmgr 里找到并删除（受限环境可能不允许，失败不影响导出 pfx）
    if (-not $SkipStore) {
      try {
        $store = New-Object System.Security.Cryptography.X509Certificates.X509Store('My', 'CurrentUser')
        $store.Open('ReadWrite')
        $store.Add($cert)
        $store.Close()
      } catch {
        Write-Tier7Log ('证书未能写入当前用户个人存储（不影响使用）：' + $_.Exception.Message) 'warn'
      }
    }
    return @{ cert = $cert; method = '.NET CertificateRequest'; pass = $pfxPass }
  } catch {
    return @{ cert = $null; method = 'none'; pass = ''; error = $_.Exception.Message }
  }
}

# 主入口：确保 kernel\cert.pfx + 口令 + 信任存在；返回状态对象
function Initialize-Tier7Cert {
  param([switch]$Force, [switch]$NoTrust, [switch]$SkipStore)

  $pfx = Join-Path $script:Tier7Kernel 'cert.pfx'
  $loc = Get-Tier7Local
  $oldPass = ''
  if ($loc.cert -and $loc.cert.pass) { $oldPass = [string]$loc.cert.pass }
  $oldThumb = ''
  if ($loc.cert -and $loc.cert.thumbprint) { $oldThumb = [string]$loc.cert.thumbprint }

  if (-not $Force) {
    $c = Open-Tier7Pfx -Path $pfx -Pass $oldPass
    if ($c) {
      $remain = ($c.NotAfter - (Get-Date)).Days
      if ($remain -gt 30) {
        $trusted = Test-Tier7CertTrusted -Thumbprint $c.Thumbprint
        if (-not $trusted -and -not $NoTrust) { $trusted = Install-Tier7CertTrust -Cert $c }
        return @{
          ok = $true; reused = $true; path = $pfx; pass = $oldPass
          thumbprint = $c.Thumbprint; notAfter = $c.NotAfter.ToString('yyyy-MM-dd')
          trusted = [bool]$trusted; days = $remain
        }
      }
      Write-Warn ('现有证书 ' + $remain + ' 天后到期，重新生成')
    } elseif (Test-Path -LiteralPath $pfx) {
      Write-Warn '现有 cert.pfx 打不开（口令不匹配或文件损坏），重新生成'
    }
  }

  $dns = Get-Tier7CertDns
  $years = Get-Tier7CertYears
  $pass = New-Tier7Password

  $made = New-Tier7CertObject -Dns $dns -Years $years -Pass $pass -SkipStore:$SkipStore
  if (-not $made -or -not $made.cert) {
    return @{ ok = $false; error = ('生成证书失败：' + $(if ($made) { $made.error } else { '未知原因' })) }
  }
  $cert = $made.cert

  try {
    $exported = $false
    $pw = ConvertTo-SecureString $pass -AsPlainText -Force
    if (Get-Command Export-PfxCertificate -ErrorAction SilentlyContinue) {
      try {
        Export-PfxCertificate -Cert ('Cert:\CurrentUser\My\' + $cert.Thumbprint) -FilePath $pfx -Password $pw -ErrorAction Stop | Out-Null
        $exported = $true
      } catch {
        Write-Tier7Log ('Export-PfxCertificate 失败，改用 .NET 导出：' + $_.Exception.Message) 'warn'
      }
    }
    if (-not $exported) {
      $bytes = $cert.Export('Pfx', $pass)
      [System.IO.File]::WriteAllBytes($pfx, $bytes)
    }
  } catch {
    return @{ ok = $false; error = ('导出 pfx 失败：' + $_.Exception.Message) }
  }

  # 自检：能用口令打开
  $check = Open-Tier7Pfx -Path $pfx -Pass $pass
  if (-not $check) {
    return @{ ok = $false; error = '导出的 pfx 无法用新口令打开' }
  }

  $trusted = $false
  if (-not $NoTrust) { $trusted = Install-Tier7CertTrust -Cert $check }

  Update-Tier7Local -Patch @{ cert = @{
    pfx = $pfx; pass = $pass; thumbprint = $check.Thumbprint
    notAfter = $check.NotAfter.ToString('yyyy-MM-dd'); trusted = [bool]$trusted
    method = $made.method; subject = $check.Subject
  } } | Out-Null

  return @{
    ok = $true; reused = $false; path = $pfx; pass = $pass
    thumbprint = $check.Thumbprint; notAfter = $check.NotAfter.ToString('yyyy-MM-dd')
    trusted = [bool]$trusted; days = $years * 365; method = $made.method
  }
}

# 卸载用：删掉本工具装进两个存储里的自签证书
function Remove-Tier7CertTrust {
  $n = 0
  foreach ($sp in @('Cert:\CurrentUser\Root', 'Cert:\CurrentUser\My')) {
    try {
      Get-ChildItem -Path $sp -ErrorAction SilentlyContinue |
        Where-Object { $_.Subject -like 'CN=hsreplay.net*' -and $_.Issuer -like 'CN=hsreplay.net*' } |
        ForEach-Object {
          try { Remove-Item -LiteralPath ($sp + '\' + $_.Thumbprint) -Force; $n++ } catch { }
        }
    } catch { }
  }
  return $n
}
