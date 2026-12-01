[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)] [string]$Remote,
  [string]$Branch = 'main',
  [int]$DebounceSeconds = 3,
  [string]$TaskName = 'lizhiguang-dev-auto-sync'
)

$ErrorActionPreference = 'Stop'
$watcher = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot 'watch-and-sync.ps1'))
if (-not (Test-Path -LiteralPath $watcher)) { throw "找不到监听脚本：$watcher" }

# Keep arguments absolute so login startup never accidentally runs the separate .codex copy.
function Quote-Argument([string]$Value) {
  return '"' + ($Value -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}
$arguments = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File ' + (Quote-Argument $watcher) +
  ' -Remote ' + (Quote-Argument $Remote) + ' -Branch ' + (Quote-Argument $Branch) +
  " -DebounceSeconds $DebounceSeconds"
$workingDirectory = Split-Path -Parent (Split-Path -Parent $watcher)
$startup = [Environment]::GetFolderPath('Startup')
$shortcutPath = Join-Path $startup "$TaskName.lnk"

$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arguments -WorkingDirectory $workingDirectory
$trigger = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
  -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew

try {
  Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings `
    -Description '登录后自动监听 lizhiguang-dev skill 变更并同步到 GitHub。' -Force | Out-Null
  Start-ScheduledTask -TaskName $TaskName
  if (Test-Path -LiteralPath $shortcutPath) { Remove-Item -LiteralPath $shortcutPath -Force }
  Write-Output "已安装并启动任务计划自动同步：$TaskName"
} catch {
  # 任务注册成功但启动失败时也清理它，避免任务和 Startup 同时存在。
  Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
  # 没有任务计划权限时使用当前用户 Startup，无需管理员权限。只在任务安装失败时保留此回退项。
  $shell = New-Object -ComObject WScript.Shell
  $shortcut = $shell.CreateShortcut($shortcutPath)
  $shortcut.TargetPath = (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')
  $shortcut.Arguments = $arguments
  $shortcut.WorkingDirectory = $workingDirectory
  $shortcut.WindowStyle = 7
  $shortcut.Save()
  Start-Process -FilePath $shortcut.TargetPath -ArgumentList $arguments -WorkingDirectory $workingDirectory -WindowStyle Hidden
  Write-Warning "任务计划权限不足，已改用当前用户 Startup 自动启动：$shortcutPath"
}
