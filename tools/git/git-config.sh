#!/usr/bin/env bash
# 跨平台 Git 全局配置脚本（GitHub 匿名邮箱推导、LF 与 UTF-8 基线）。
set -Eeuo pipefail

show_help() {
    cat <<'EOF'
用法: bash tools/git/git-config.sh [-h|--help]
交互配置全局 Git 用户名、提交邮箱（支持查询 GitHub API 自动推导匿名邮箱）、换行与编码基线。
  -h, --help  显示帮助

Linux / Git Bash:
  curl -fsSL https://raw.githubusercontent.com/Lokyael/vpsbase/main/tools/git/git-config.sh | bash
Windows pwsh:
  sh.exe -c "curl -fsSL https://raw.githubusercontent.com/Lokyael/vpsbase/main/tools/git/git-config.sh | bash"
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) show_help; exit 0 ;;
        *) printf '✗ 未知参数: %s\n' "$1" >&2; exit 1 ;;
    esac
done

command -v git >/dev/null 2>&1 || { printf '✗ 缺少依赖: git\n' >&2; exit 1; }

read_global_key() {
    local key="$1" val rc=0
    val=$(git config --global --get "$key" 2>/dev/null) || rc=$?
    if [[ $rc -eq 0 ]]; then
        printf '%s' "$val"
        return 0
    fi
    if [[ $rc -eq 1 ]]; then
        return 0
    fi
    printf '✗ 无法读取全局 Git 配置 (%s)，请先排查现有配置文件\n' "$key" >&2
    return 1
}

CURRENT_USER=$(read_global_key user.name)
CURRENT_EMAIL=$(read_global_key user.email)

read -rp "GitHub 用户名${CURRENT_USER:+ [默认 $CURRENT_USER]}: " GIT_USER < /dev/tty || { printf '✗ 无法读取用户名，输入已取消或终端不可用\n' >&2; exit 1; }
GIT_USER="${GIT_USER:-$CURRENT_USER}"
[[ -n "$GIT_USER" ]] || { printf '✗ 用户名不能为空\n' >&2; exit 1; }

AUTO_EMAIL=""
if [[ -z "$CURRENT_EMAIL" && "$GIT_USER" =~ ^[A-Za-z0-9-]+$ ]] && command -v curl >/dev/null 2>&1; then
    API_BODY=$(curl -fsS --connect-timeout 3 -m 3 "https://api.github.com/users/$GIT_USER" 2>/dev/null || true)
    USER_ID=$(printf '%s' "$API_BODY" | grep -oE '"id"[[:space:]]*:[[:space:]]*[0-9]+' | head -n 1 | grep -oE '[0-9]+' || true)
    [[ -n "$USER_ID" ]] && AUTO_EMAIL="${USER_ID}+${GIT_USER}@users.noreply.github.com"
fi

DEFAULT_EMAIL="${CURRENT_EMAIL:-$AUTO_EMAIL}"
if [[ -n "$DEFAULT_EMAIL" ]]; then
    read -rp "提交邮箱 [默认 $DEFAULT_EMAIL]: " GIT_EMAIL < /dev/tty || { printf '✗ 无法读取邮箱，输入已取消或终端不可用\n' >&2; exit 1; }
    GIT_EMAIL="${GIT_EMAIL:-$DEFAULT_EMAIL}"
else
    read -rp "请输入 Git 提交邮箱: " GIT_EMAIL < /dev/tty || { printf '✗ 无法读取邮箱，输入已取消或终端不可用\n' >&2; exit 1; }
fi
[[ -n "$GIT_EMAIL" ]] || { printf '✗ 邮箱不能为空\n' >&2; exit 1; }

MANAGED_KEYS=(
    user.name
    user.email
    init.defaultBranch
    push.autoSetupRemote
    pull.rebase
    fetch.prune
    core.autocrlf
    core.eol
    core.safecrlf
    core.quotepath
    i18n.commitEncoding
    i18n.logOutputEncoding
)
MANAGED_VALUES=(
    "$GIT_USER"
    "$GIT_EMAIL"
    main
    true
    false
    true
    false
    lf
    warn
    false
    utf-8
    utf-8
)

APPLIED_KEYS=()
for i in "${!MANAGED_KEYS[@]}"; do
    key="${MANAGED_KEYS[$i]}"
    val="${MANAGED_VALUES[$i]}"
    if ! git config --global "$key" "$val"; then
        printf '✗ 写入全局 Git 配置失败: %s（已完成: %s）\n' "$key" "${APPLIED_KEYS[*]:-无}" >&2
        exit 1
    fi
    APPLIED_KEYS+=("$key")
done

for key in "${MANAGED_KEYS[@]}"; do
    printf '%s=%s\n' "$key" "$(git config --global --get "$key")"
done
