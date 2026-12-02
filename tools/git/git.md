# Git

跨平台 Git 基础配置、VPS 专用 Deploy Key 绑定与常用分支操作。

## 基础配置

### 1. 开启 GitHub 匿名邮箱

在 GitHub **Settings** → **Emails** 开启：
- **Keep my email addresses private**；
- **Block command line pushes that expose my email**；
- 记下匿名邮箱（`[ID]+[username]@users.noreply.github.com`）。

### 2. 跨平台全局配置

交互配置 `user.name`、`user.email`（全局邮箱尚未配置时支持按 GitHub 用户名自动推导匿名邮箱）、锁定 LF 与 UTF-8 并开启自动追踪推送：

- **Linux `[bash]`**：
  ```bash
  curl -fsSL https://raw.githubusercontent.com/Lokyael/vpsbase/main/tools/git/git-config.sh | bash
  ```
- **Windows `[pwsh]`**：
  ```powershell
  sh.exe -c "curl -fsSL https://raw.githubusercontent.com/Lokyael/vpsbase/main/tools/git/git-config.sh | bash"
  ```

## VPS 终端开发

### 1. 仓库初始化与 Deploy Key 绑定 `[Linux]`

交互生成、导入或复用 `~/.ssh/<REPO>` Deploy Key，设置仓库 `core.sshCommand` 并完成克隆或拉取同步（新生成密钥后若在确认步骤取消，密钥将保留在 `~/.ssh/<REPO>` 供下次复用，不修改目标仓库）：

```bash
curl -fsSL https://raw.githubusercontent.com/Lokyael/vpsbase/main/tools/git/git-deploy.sh | bash
```

### 2. GitHub 分支保护

在 **Settings** → **Rules** → **Rulesets** 对 `main` 开启：**Block force pushes**、**Block deletions**、**Require a pull request before merging**。

### 3. 日常分支开发推送

```bash
# 分支开发并推送 PR
git checkout -b dev
git add .
git commit -m "[HERE_MSG]"
git push
```

### 4. 重置历史（破坏性操作，需单独授权）

> 该操作会以 `git push -f` 覆盖远端历史，与上节 `Block force pushes` 保护规则冲突；仅在明确获准重置个人仓库且临时放行强推时使用。

```bash
# 孤儿分支抹平历史为单根提交
(
git branch -D temp_branch 2>/dev/null || true
git checkout --orphan temp_branch
git add -A
git commit -m "[HERE_MSG]"
git branch -D main
git branch -m main
git branch -u origin/main main
git reflog expire --expire=now --all && git gc --prune=now
)
git push -f origin main
```
