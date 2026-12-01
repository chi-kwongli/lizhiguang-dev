# lizhiguang-dev

lizhiguang 的个人编程开发协作 skill，适用于代码修改、排障、架构优化、测试、Git 交付和部署，并持续沉淀协作偏好。

## 安装

### Claude Code / CC GUI

```powershell
$skillRoot = "$env:USERPROFILE\.claude\skills"
git clone https://github.com/chi-kwongli/lizhiguang-dev.git "$skillRoot\lizhiguang-dev"
```

已有目录更新：

```powershell
git -C "$env:USERPROFILE\.claude\skills\lizhiguang-dev" pull --ff-only
```

重启 Claude Code 或在 CC GUI 的 Skills 页面点击刷新，调用名称为 `$lizhiguang-dev`。自动同步始终使用当前 `.claude` 副本，不会修改独立的 `.codex` 副本。

### Linux / WSL

```bash
mkdir -p ~/.claude/skills
git clone https://github.com/chi-kwongli/lizhiguang-dev.git ~/.claude/skills/lizhiguang-dev
```

## 自动同步到 GitHub

首次配置远端并推送：

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\sync-github.ps1 -Remote https://github.com/chi-kwongli/lizhiguang-dev.git
```

脚本使用 Git Credential Manager 或 SSH 认证，不把 Token 写进 URL、日志或仓库。

启动文件监听同步：

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\watch-and-sync.ps1 -Remote https://github.com/chi-kwongli/lizhiguang-dev.git
```

监听进程每秒轮询 Git 状态，启动时也会检查积压变化；稳定 3 秒后自动追加 `CHANGELOG.md`、提交并推送。GitHub 暂时不可用时会记录仓库外的日志，并每 30 秒重试。仅白名单内的 skill 文件会触发同步；学习记录 `references/learning-log.md` 也会同步；`.git`、ignored 文件和白名单外路径不会被提交。未推送的本地提交即使没有新文件变化也会继续推送。日志默认写入 `%LOCALAPPDATA%\lizhiguang-dev\auto-sync.log`，不写入 skill 仓库。停止监听可关闭对应 PowerShell 进程；需要长期运行时可通过任务计划程序在登录时启动。

安装为当前 Windows 用户的登录自动同步（优先任务计划；无权限时自动使用 Startup 启动项）：

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\install-auto-sync.ps1 -Remote https://github.com/chi-kwongli/lizhiguang-dev.git
```

移除自动同步任务（只删除本脚本创建的任务/启动项，不主动停止其他监听进程）：

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\uninstall-auto-sync.ps1
```

## 更新日志

每次自动同步会追加到 [CHANGELOG.md](CHANGELOG.md)，长期偏好仍记录在 `references/learning-log.md`。更新日志不记录密码、Token、Cookie 或业务数据。
