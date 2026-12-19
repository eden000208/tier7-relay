# SPDX-License-Identifier: GPL-3.0-only
param([string]$Config,[switch]$Restore)
$ErrorActionPreference='Stop'
if (!$Config) {
  Add-Type -AssemblyName System.Windows.Forms
  $dialog=New-Object System.Windows.Forms.OpenFileDialog
  $dialog.Filter='HDT|HearthstoneDeckTracker.exe.config'
  if ($dialog.ShowDialog() -ne 'OK') { exit 0 }
  $Config=$dialog.FileName
}
$file=Get-Item -LiteralPath $Config
if ($file.Name -ne 'HearthstoneDeckTracker.exe.config') { throw '请选择 HDT 的 exe.config 文件' }
$backup=$file.FullName+'.tier7.bak'
if ($Restore) {
  if (!(Test-Path -LiteralPath $backup)) { throw '找不到原始备份' }
  [IO.File]::Copy($backup,$file.FullName,$true)
  Write-Host '已恢复首次备份。'
  exit 0
}
$port=if ($env:TIER7_PORT) {[int]$env:TIER7_PORT} else {28317}
if ($port -lt 1 -or $port -gt 65534) { throw '代理端口无效' }
$xml=New-Object System.Xml.XmlDocument
$xml.XmlResolver=$null
$xml.PreserveWhitespace=$true
$xml.Load($file.FullName)
$root=$xml.SelectSingleNode('/configuration')
if (!$root) { throw '未找到 configuration 节点' }
$net=$root.SelectSingleNode('system.net')
if (!$net) { $net=$root.AppendChild($xml.CreateElement('system.net')) }
$old=$net.SelectSingleNode('defaultProxy')
if ($old) { [void]$net.RemoveChild($old) }
$proxy=$net.AppendChild($xml.CreateElement('defaultProxy'))
$proxy.SetAttribute('useDefaultCredentials','false')
$p=$proxy.AppendChild($xml.CreateElement('proxy'))
$p.SetAttribute('proxyaddress',"http://127.0.0.1:$port")
$p.SetAttribute('bypassonlocal','true')
$list=$proxy.AppendChild($xml.CreateElement('bypasslist'))
[void]$list.AppendChild($xml.CreateElement('clear'))
$rule=$list.AppendChild($xml.CreateElement('add'))
$rule.SetAttribute('address','^(?!https://(?:(?:www|api)\.)?hsreplay\.net(?::443)?(?:/|$)).*')
if (!(Test-Path -LiteralPath $backup)) { [IO.File]::Copy($file.FullName,$backup) }
$tmp=$file.FullName+'.'+[guid]::NewGuid()+'.tmp'
$xml.Save($tmp)
[IO.File]::Replace($tmp,$file.FullName,$file.FullName+'.tier7.previous')
Write-Host '已更新 HDT 代理。请在启动看板后重启 HDT。'

