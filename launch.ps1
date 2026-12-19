# SPDX-License-Identifier: GPL-3.0-only
param([switch]$Stop,[switch]$NoBrowser)
$ErrorActionPreference='Stop'
$port=if ($env:TIER7_PORT) {[int]$env:TIER7_PORT} else {28317}
$base="http://127.0.0.1:$($port+1)"
function Test-Tier7Dashboard {
  try { (Invoke-RestMethod "$base/status" -TimeoutSec 2 -UseBasicParsing).app -eq 'tier7-relay-v2' }
  catch { $false }
}
if ($Stop) {
  if (Test-Tier7Dashboard) {
    Invoke-RestMethod "$base/stop" -Method Post -Headers @{Origin=$base} -UseBasicParsing | Out-Null
  } else { Write-Host '没有找到运行中的 v2 服务。' }
  exit 0
}
if (Test-Tier7Dashboard) {
  if (!$NoBrowser) { Start-Process "$base/" }
  exit 0
}
$node=(Get-Command node.exe -ErrorAction Stop).Source
Set-Location -LiteralPath $PSScriptRoot
$opened=$false
for ($attempt=0; $attempt -lt 3; $attempt++) {
  $proc=Start-Process -FilePath $node -ArgumentList 'proxy.js' -WorkingDirectory $PSScriptRoot -NoNewWindow -PassThru
  $handle=$proc.Handle
  for ($i=0; $i -lt 30 -and !$proc.HasExited; $i++) {
    Start-Sleep -Milliseconds 200
    if (Test-Tier7Dashboard) {
      if (!$NoBrowser -and !$opened) { Start-Process "$base/"; $opened=$true }
      break
    }
  }
  $proc.WaitForExit()
  if ($proc.ExitCode -eq 0) { exit 0 }
  Start-Sleep -Seconds 1
}
throw '启动失败，请检查 Node.js 版本、端口占用和环境变量。'


