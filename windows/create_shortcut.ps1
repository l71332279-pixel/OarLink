$ErrorActionPreference = 'Stop'
$appDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$desktop = [Environment]::GetFolderPath('Desktop')
$lnkPath = Join-Path $desktop 'OarLink.lnk'
$wscriptExe = Join-Path $env:SystemRoot 'System32\wscript.exe'
if (-not (Test-Path -LiteralPath $wscriptExe)) { $wscriptExe = 'wscript.exe' }
$ws = New-Object -ComObject WScript.Shell
$s = $ws.CreateShortcut($lnkPath)
$s.TargetPath = $wscriptExe
$s.Arguments = '"' + (Join-Path $appDir 'launch.vbs') + '"'
$s.WorkingDirectory = $appDir
$s.IconLocation = (Join-Path $appDir 'AppIcon.ico') + ',0'
$s.Description = 'OarLink SSL VPN'
$s.Save()
Write-Host "OK: 已在桌面创建「OarLink」快捷方式（带交叉船桨图标）。"
