param(
    [string]$GatewayDir
)

$ErrorActionPreference = 'Stop'
$proxyDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$manager = Join-Path $proxyDir 'WorkBuddyManager.ps1'
if (-not (Test-Path -LiteralPath $manager)) {
    throw "找不到管理脚本：$manager"
}

$powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (-not (Test-Path -LiteralPath $powershell)) {
    $powershell = 'powershell.exe'
}

$arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -STA -File "' + $manager + '"'
if ($GatewayDir) {
    $arguments += ' -GatewayDir "' + $GatewayDir + '"'
}

$desktop = [Environment]::GetFolderPath('Desktop')
$shortcutPath = Join-Path $desktop 'WorkBuddy 服务管理.lnk'
$shell = New-Object -ComObject WScript.Shell
$shortcut = $shell.CreateShortcut($shortcutPath)
$shortcut.TargetPath = $powershell
$shortcut.Arguments = $arguments
$shortcut.WorkingDirectory = $proxyDir
$shortcut.WindowStyle = 7
$shortcut.Description = 'WorkBuddy 本地服务管理（手动启停）'
$shortcut.IconLocation = $powershell + ',0'
$shortcut.Save()

Write-Output "已创建桌面快捷方式：$shortcutPath"
