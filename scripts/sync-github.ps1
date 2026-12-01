[CmdletBinding()]
param(
  [string]$Remote = '',
  [string]$Branch = 'main',
  [string]$Message = '',
  [switch]$SkipChangelog
)

$ErrorActionPreference = 'Stop'
$Root = [IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))
Set-Location -LiteralPath $Root
$env:GIT_TERMINAL_PROMPT = '0'
$env:GCM_INTERACTIVE = 'Never'

$script:LastGitExitCode = 0
function Invoke-Git {
  param([Parameter(Mandatory = $true)][string[]]$Arguments, [switch]$AllowFailure)
  $savedPreference = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try { $output = @(& git @Arguments 2>&1); $script:LastGitExitCode = $LASTEXITCODE }
  finally { $ErrorActionPreference = $savedPreference }
  if ($script:LastGitExitCode -ne 0 -and -not $AllowFailure) {
    $details = (($output | ForEach-Object { $_.ToString() }) -join ' ').Trim()
    $details = $details -replace '(?i)(https?://)[^\s/@]+:[^\s/@]+@', '$1***:***@'
    $details = $details -replace '(?i)(token|password|secret|authorization)[=:][^\s]+', '$1=***'
    if ($details.Length -gt 300) { $details = $details.Substring(0, 300) }
    throw "git 命令失败（退出码 $script:LastGitExitCode）：git $($Arguments -join ' ') $details"
  }
  return $output
}

function Test-AllowPath([string]$Path) {
  $p = $Path.Replace('\', '/')
  if ($p -ieq 'references/learning-log.md') { return $false }
  return ($p -ieq 'SKILL.md' -or $p -ieq 'README.md' -or $p -ieq 'CHANGELOG.md' -or
    $p -ieq '.gitignore' -or $p -match '^(agents|references|scripts|tests|docs)/')
}

function Get-StatusPaths {
  $lines = @(Invoke-Git -Arguments @('status', '--porcelain=v1', '--untracked-files=all'))
  $paths = @()
  foreach ($lineObject in $lines) {
    $line = $lineObject.ToString()
    if ($line.Length -lt 3) { continue }
    $path = $line.Substring(3)
    if ($path -match ' -> ') { $path = ($path -split ' -> ')[-1] }
    $paths += $path
  }
  return $paths
}

function Get-StagedPaths {
  return @(Invoke-Git -Arguments @('diff', '--cached', '--name-only')) | ForEach-Object { $_.ToString() }
}

function Assert-StagedPathsSafe {
  foreach ($path in @(Get-StagedPaths)) {
    $normalized = $path.Replace('\', '/')
    if (-not (Test-AllowPath $path) -and $normalized -ine 'references/learning-log.md') {
      throw "检测到不在同步白名单中的已暂存文件，已安全停止：$path"
    }
  }
}

function Get-RemoteRef([string]$Name) {
  $null = Invoke-Git -Arguments @('show-ref', '--verify', '--quiet', "refs/remotes/origin/$Name") -AllowFailure
  if ($script:LastGitExitCode -eq 0) { return "refs/remotes/origin/$Name" }
  return $null
}

function Get-Divergence([string]$Name) {
  $ref = Get-RemoteRef $Name
  $head = @(Invoke-Git -Arguments @('rev-parse', '--verify', 'HEAD') -AllowFailure)
  $hasHead = $script:LastGitExitCode -eq 0
  if (-not $ref -or -not $hasHead) {
    return [pscustomobject]@{ Ahead = 0; Behind = 0; HasRemote = [bool]$ref; HasHead = $hasHead }
  }
  $counts = @(Invoke-Git -Arguments @('rev-list', '--left-right', '--count', "HEAD...$ref"))
  $parts = ($counts | Select-Object -First 1).ToString().Trim() -split '\s+'
  if ($parts.Count -ne 2) { throw '无法安全判断本地与远程分支的差异。' }
  return [pscustomobject]@{ Ahead = [int]$parts[0]; Behind = [int]$parts[1]; HasRemote = $true; HasHead = $true }
}

if (-not (Test-Path -LiteralPath (Join-Path $Root '.git'))) {
  $null = Invoke-Git -Arguments @('init', '-b', $Branch)
}
$currentBranch = (Invoke-Git -Arguments @('branch', '--show-current') | Select-Object -First 1).ToString().Trim()
if ($currentBranch -ne $Branch) {
  throw "当前分支为 '$currentBranch'，预期为 '$Branch'；不会自动改名或切换分支。"
}

$origin = @(Invoke-Git -Arguments @('remote', 'get-url', 'origin') -AllowFailure)
if ($Remote) {
  if ($script:LastGitExitCode -ne 0) {
    $null = Invoke-Git -Arguments @('remote', 'add', 'origin', $Remote)
  } elseif (($origin | Select-Object -First 1).ToString().Trim() -ne $Remote) {
    throw 'origin 已存在但地址不匹配；不会覆盖现有远端配置。'
  }
} elseif ($script:LastGitExitCode -ne 0) {
  throw '未配置 GitHub 远端。请使用 -Remote 配置 origin。'
}
$null = Invoke-Git -Arguments @('remote', 'get-url', 'origin')

$allDirty = @(Get-StatusPaths)
Assert-StagedPathsSafe
$allowedDirty = @($allDirty | Where-Object { Test-AllowPath $_ })
$hasAllowedWork = $allowedDirty.Count -gt 0

# 忽略的文件和白名单之外的文件不触发提交；但已经领先的提交仍须尝试推送。
if (-not $hasAllowedWork) {
  $divergence = Get-Divergence $Branch
  if (-not $divergence.HasHead -or ($divergence.HasRemote -and $divergence.Ahead -eq 0 -and $divergence.Behind -eq 0)) {
    Write-Output '没有需要同步的变化。'
    exit 0
  }
}

# 先 fetch 再提交，避免在远程已有新提交时制造不安全的本地提交。
$null = Invoke-Git -Arguments @('fetch', '--prune', 'origin')
$divergence = Get-Divergence $Branch
if ($divergence.Behind -gt 0) {
  throw "远程分支 '$Branch' 含有本地没有的提交；不会自动合并或覆盖远程。"
}
if ($divergence.Ahead -gt 0 -and $divergence.Behind -gt 0) {
  throw "本地分支 '$Branch' 与远程已分叉；不会自动合并或强推。"
}

if ($hasAllowedWork) {
  $otherDirty = @($allowedDirty | Where-Object {
      $_.Replace('\', '/') -ine 'CHANGELOG.md' -and $_.Replace('\', '/') -ine 'references/learning-log.md'
    })
  $changelogDirty = @($allDirty | Where-Object { $_.Replace('\', '/') -ieq 'CHANGELOG.md' }).Count -gt 0
  if (-not $SkipChangelog -and $otherDirty.Count -gt 0 -and -not $changelogDirty) {
    $date = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $changedFiles = ($otherDirty | ForEach-Object { $_.Replace('\', '/') }) -join ', '
    Add-Content -LiteralPath (Join-Path $Root 'CHANGELOG.md') -Value "`n- $date - 自动同步 skill 变更 - 文件：$changedFiles" -Encoding UTF8
  }

  $allowRoots = @('SKILL.md', 'README.md', 'CHANGELOG.md', '.gitignore', 'agents', 'references', 'scripts', 'tests', 'docs')
  $files = @(Invoke-Git -Arguments (@('ls-files', '--cached', '--others', '--exclude-standard', '--') + $allowRoots)) |
    ForEach-Object { $_.ToString() } | Where-Object { Test-AllowPath $_ }
  if ($files.Count -gt 0) { $null = Invoke-Git -Arguments (@('add', '--') + $files) }
  Assert-StagedPathsSafe
  $pending = @(Get-StagedPaths)
  if ($pending.Count -gt 0) {
    if (-not $Message) { $Message = "chore: 更新个人开发 skill $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" }
    $null = Invoke-Git -Arguments @('commit', '-m', $Message)
  }
}

$divergence = Get-Divergence $Branch
if ($divergence.Behind -gt 0) {
  throw "远程分支 '$Branch' 在同步期间发生变化；不会强推。"
}
if ($divergence.HasHead -and (-not $divergence.HasRemote -or $divergence.Ahead -gt 0)) {
  $null = Invoke-Git -Arguments @('push', '-u', 'origin', $Branch)
  Write-Output "已推送：$Branch"
} elseif ($divergence.HasHead -and $divergence.Ahead -eq 0) {
  Write-Output '没有需要推送的提交。'
} else {
  throw '没有可推送的提交；同步未完成。'
}
