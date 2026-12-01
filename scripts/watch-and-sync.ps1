[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)] [string]$Remote,
  [string]$Branch = 'main',
  [int]$DebounceSeconds = 3,
  [string]$LogPath = '',
  [switch]$Once
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)
$env:GIT_TERMINAL_PROMPT = '0'
$env:GCM_INTERACTIVE = 'Never'
$Root = [IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))
$Sync = Join-Path $PSScriptRoot 'sync-github.ps1'
if (-not $LogPath) {
  $logDirectory = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'lizhiguang-dev'
  $LogPath = Join-Path $logDirectory 'auto-sync.log'
}
$LogPath = [IO.Path]::GetFullPath($LogPath)
if ($LogPath.StartsWith($Root.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
  throw 'LogPath 必须位于 skill 仓库之外。'
}
$logDirectory = Split-Path -Parent $LogPath
if (-not (Test-Path -LiteralPath $logDirectory)) { New-Item -ItemType Directory -Path $logDirectory -Force | Out-Null }

function Write-Log([string]$Message) {
  $safe = $Message -replace '(?i)(https?://)[^\s/@]+:[^\s/@]+@', '$1***:***@'
  $safe = $safe -replace '(?i)(token|password|secret|authorization)[=:][^\s]+', '$1=***'
  Add-Content -LiteralPath $LogPath -Value ("{0} {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $safe) -Encoding UTF8
}

function Get-AllowedPath([string]$Path) {
  $p = $Path.Replace('\', '/')
  if ($p -ieq 'references/learning-log.md') { return $false }
  return ($p -ieq 'SKILL.md' -or $p -ieq 'README.md' -or $p -ieq 'CHANGELOG.md' -or
    $p -ieq '.gitignore' -or $p -match '^(agents|references|scripts|tests|docs)/')
}

function Invoke-GitText([string[]]$Arguments) {
  $savedPreference = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try { $result = @(& git -C $Root @Arguments 2>$null); $code = $LASTEXITCODE }
  finally { $ErrorActionPreference = $savedPreference }
  $script:ProbeExitCode = $code
  if ($code -ne 0) { return $null }
  return $result
}

function Get-Signature {
  $statusText = @(Invoke-GitText @('status', '--porcelain=v1', '-z', '--untracked-files=all')) -join "`n"
  if ($script:ProbeExitCode -ne 0) { return 'GITERROR=status' }
  $records = $statusText -split "`0"
  $status = @(for ($i = 0; $i -lt $records.Count; $i++) {
    $line = $records[$i]
    if ($line.Length -lt 3) { continue }
    $path = $line.Substring(3)
    if ($line.Substring(0, 2) -match '[RC]') { $i++ }
    if (Get-AllowedPath $path) {
      $file = Join-Path $Root $path
      $version = if (Test-Path -LiteralPath $file -PathType Leaf) { (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash } else { 'deleted' }
      "$line|$version"
    }
  })
  $head = @(Invoke-GitText @('rev-parse', '--verify', 'HEAD')) | Select-Object -First 1
  $remoteHead = @(Invoke-GitText @('rev-parse', '--verify', "refs/remotes/origin/$Branch")) | Select-Object -First 1
  $ahead = @(Invoke-GitText @('rev-list', '--count', "refs/remotes/origin/$Branch..HEAD")) | Select-Object -First 1
  if (-not $remoteHead -and $head) { $ahead = '1' }
  elseif ($null -eq $ahead) { $ahead = '0' }
  $items = @($status) + @("HEAD=$head", "ORIGIN=$remoteHead", "AHEAD=$ahead")
  return (($items | ForEach-Object { $_.ToString() }) -join "`n")
}

function Test-SignatureNeedsSync([string]$Signature) {
  foreach ($line in ($Signature -split "`n")) {
    if ($line -and $line -notmatch '^(HEAD|ORIGIN)=' -and $line -notmatch '^AHEAD=0$') { return $true }
    if ($line -match '^AHEAD=([1-9][0-9]*)$') { return $true }
  }
  return $false
}

# A named mutex prevents a task and a Startup fallback from syncing this same root twice.
$sha = [Security.Cryptography.SHA256]::Create()
$mutexRoot = ((Resolve-Path -LiteralPath $Root).Path).TrimEnd('\').ToLowerInvariant()
$hash = ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($mutexRoot))).Replace('-', '')).Substring(0, 24)
$mutex = New-Object Threading.Mutex($false, "Local\lizhiguang-dev-auto-sync-$hash")
try {
  if (-not $mutex.WaitOne(0)) { Write-Log '已有另一个监听进程运行，退出。'; exit 0 }
} catch [Threading.AbandonedMutexException] { }

$previous = Get-Signature
$pending = Test-SignatureNeedsSync $previous
$changedAt = Get-Date
$retryAt = Get-Date
Write-Log "开始监听：$Root"
try {
  while ($true) {
    $now = Get-Date
    $current = Get-Signature
    if ($current -ne $previous) {
      $previous = $current
      $pending = $true
      $changedAt = $now
    }

    $shouldTry = $pending -and (($now - $changedAt).TotalSeconds -ge [Math]::Max(0, $DebounceSeconds)) -and ($now -ge $retryAt)
    if ($shouldTry) {
      $args = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Sync, '-Branch', $Branch, '-Remote', $Remote)
      $savedPreference = $ErrorActionPreference
      $ErrorActionPreference = 'Continue'
      try { $output = @(& powershell.exe @args 2>&1); $exitCode = $LASTEXITCODE }
      finally { $ErrorActionPreference = $savedPreference }
      if ($exitCode -eq 0) {
        Write-Log (($output | ForEach-Object { $_.ToString() }) -join ' ')
        $previous = Get-Signature
        $pending = Test-SignatureNeedsSync $previous
        $changedAt = Get-Date
        $retryAt = $changedAt
      } else {
        # Raw child stderr may include Git URLs / credential-helper or hook secrets.
        Write-Log "自动同步失败（退出码 $exitCode），30 秒后重试；请手动运行 sync-github.ps1 检查分支、远端、认证及 Git 配置。"
        $pending = $true
        $retryAt = (Get-Date).AddSeconds(30)
      }
      if ($Once) { break }
    } elseif ($Once -and -not $pending) {
      break
    }
    Start-Sleep -Seconds 1
  }
} finally {
  if ($mutex) { $mutex.ReleaseMutex(); $mutex.Dispose() }
}
