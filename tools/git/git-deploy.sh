#!/usr/bin/env bash
# GitHub 仓库初始化与 SSH Deploy Key 绑定脚本（Linux 终端开发）。
set -Eeuo pipefail

show_help() {
    cat <<'EOF'
用法: bash tools/git/git-deploy.sh [-h|--help]
交互绑定 ~/.ssh/<REPO> Deploy Key、设置仓库 core.sshCommand 并克隆或拉取同步。
  -h, --help  显示帮助

Linux:
  curl -fsSL https://raw.githubusercontent.com/Lokyael/vpsbase/main/tools/git/git-deploy.sh | bash
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) show_help; exit 0 ;;
        *) printf '✗ 未知参数: %s\n' "$1" >&2; exit 1 ;;
    esac
done

for tool in git ssh ssh-keygen; do
    command -v "$tool" >/dev/null 2>&1 || { printf '✗ 缺少依赖: %s\n' "$tool" >&2; exit 1; }
done

STAGE_DIR=""
cleanup_stage() {
    [[ -n "$STAGE_DIR" ]] && rm -rf -- "$STAGE_DIR" 2>/dev/null || true
}
trap cleanup_stage EXIT

DEFAULT_USER=$(git config --global --get user.name 2>/dev/null || true)
read -rp "GitHub 用户名${DEFAULT_USER:+ [默认 $DEFAULT_USER]}: " USER < /dev/tty || { printf '✗ 无法读取用户名，输入已取消或终端不可用\n' >&2; exit 1; }
USER="${USER:-$DEFAULT_USER}"
read -rp "仓库名称: " REPO < /dev/tty || { printf '✗ 无法读取仓库名称，输入已取消或终端不可用\n' >&2; exit 1; }
[[ -n "$USER" && -n "$REPO" ]] || { printf '✗ 用户名与仓库名均不能为空\n' >&2; exit 1; }
[[ "$USER" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]] || { printf '✗ GitHub 用户名格式无效: %s\n' "$USER" >&2; exit 1; }
if [[ ! "$REPO" =~ ^[A-Za-z0-9._-]+$ || "$REPO" == "." || "$REPO" == ".." ]]; then
    printf '✗ 仓库名称格式无效: %s\n' "$REPO" >&2
    exit 1
fi

[[ "$(basename "$PWD")" == "$REPO" ]] && DEFAULT_DIR="$PWD" || DEFAULT_DIR="${PWD%/}/$REPO"
read -rp "仓库最终路径 [默认 $DEFAULT_DIR]: " REPO_DIR < /dev/tty || { printf '✗ 无法读取仓库路径，输入已取消或终端不可用\n' >&2; exit 1; }
REPO_DIR="${REPO_DIR:-$DEFAULT_DIR}"
REPO_DIR="${REPO_DIR/#\~/$HOME}"
[[ -d "$REPO_DIR" && ! -e "$REPO_DIR/.git" && -n "$(ls -A "$REPO_DIR" 2>/dev/null)" ]] && REPO_DIR="${REPO_DIR%/}/$REPO"
printf '   最终路径: %s\n' "$REPO_DIR"

if [[ -e "$REPO_DIR/.git" ]]; then
    ORIGIN_URL=$(git -C "$REPO_DIR" remote get-url origin 2>/dev/null || true)
    EXPECTED_SLUG="${USER,,}/${REPO,,}"
    NORMALIZED_ORIGIN="${ORIGIN_URL,,}"
    NORMALIZED_ORIGIN="${NORMALIZED_ORIGIN%.git}"
    case "$NORMALIZED_ORIGIN" in
        "git@github.com:${EXPECTED_SLUG}"|"ssh://git@github.com/${EXPECTED_SLUG}"|"https://github.com/${EXPECTED_SLUG}") ;;
        *)
            printf '✗ 目标目录已有仓库，但 origin (%s) 与 %s/%s 不匹配，已中止\n' "${ORIGIN_URL:-未配置}" "$USER" "$REPO" >&2
            exit 1
            ;;
    esac
fi

KEY="$HOME/.ssh/$REPO"
if [[ -L "$KEY" || -d "$KEY" || -L "${KEY}.pub" || -d "${KEY}.pub" ]]; then
    printf '✗ 目标密钥路径存在非普通文件或符号链接: %s\n' "$KEY" >&2
    exit 1
fi

mkdir -p "$HOME/.ssh"
chmod 700 "$HOME/.ssh"

make_stage_dir() {
    if [[ -z "$STAGE_DIR" ]]; then
        STAGE_DIR=$(umask 077 && mktemp -d "$HOME/.ssh/.deploy-stage.XXXXXX")
    fi
}

USE_EXISTING=false
if [[ -f "$KEY" ]]; then
    read -rp "检测到已有密钥 $KEY，直接复用？[Y/n]: " REUSE_KEY < /dev/tty || { printf '✗ 输入已取消或终端不可用\n' >&2; exit 1; }
    [[ "${REUSE_KEY:-y}" =~ ^[yY]$ ]] && USE_EXISTING=true
fi

if [[ "$USE_EXISTING" == "false" ]]; then
    read -rp "已有私钥文件路径 [回车自动生成新密钥]: " KEY_SRC < /dev/tty || { printf '✗ 输入已取消或终端不可用\n' >&2; exit 1; }
    make_stage_dir
    if [[ -n "$KEY_SRC" ]]; then
        KEY_SRC="${KEY_SRC/#\~/$HOME}"
        [[ -f "$KEY_SRC" && ! -d "$KEY_SRC" ]] || { printf '✗ 找不到私钥文件: %s\n' "$KEY_SRC" >&2; exit 1; }
        (umask 077 && cp -f "$KEY_SRC" "$STAGE_DIR/key")
        chmod 600 "$STAGE_DIR/key"
        if ! ssh-keygen -y -f "$STAGE_DIR/key" > "$STAGE_DIR/key.pub" 2>/dev/null; then
            printf '✗ 无效或无法读取的私钥文件: %s（未修改已有密钥）\n' "$KEY_SRC" >&2
            exit 1
        fi
        chmod 644 "$STAGE_DIR/key.pub"
        mv -f "$STAGE_DIR/key" "$KEY"
        mv -f "$STAGE_DIR/key.pub" "${KEY}.pub"
    else
        (umask 077 && ssh-keygen -t ed25519 -f "$STAGE_DIR/key" -C "deploy_$REPO" -N "" >/dev/null)
        chmod 600 "$STAGE_DIR/key"
        chmod 644 "$STAGE_DIR/key.pub"
        mv -f "$STAGE_DIR/key" "$KEY"
        mv -f "$STAGE_DIR/key.pub" "${KEY}.pub"
        printf '\nGitHub 仓库 Settings -> Deploy keys 公钥 (需写权限则勾选 Allow write access):\n\n'
        cat "${KEY}.pub"
        printf '\n'
        read -rp "已在 GitHub 添加该公钥？[y/N]: " READY < /dev/tty || { printf '✗ 输入已取消或终端不可用\n' >&2; exit 1; }
        [[ "$READY" =~ ^[yY]$ ]] || { printf '已取消（新密钥保留在 %s）\n' "$KEY"; exit 0; }
    fi
fi

chmod 600 "$KEY"
make_stage_dir
if ! ssh-keygen -y -f "$KEY" > "$STAGE_DIR/derived.pub" 2>/dev/null; then
    printf '✗ 无法从已有私钥推导公钥: %s\n' "$KEY" >&2
    exit 1
fi
if [[ ! -s "${KEY}.pub" ]]; then
    chmod 644 "$STAGE_DIR/derived.pub"
    mv -f "$STAGE_DIR/derived.pub" "${KEY}.pub"
else
    DERIVED_PUB=$(awk 'NF >= 2 { print $1 " " $2; exit }' "$STAGE_DIR/derived.pub")
    EXISTING_PUB=$(awk 'NF >= 2 { print $1 " " $2; exit }' "${KEY}.pub")
    if [[ -z "$DERIVED_PUB" || "$DERIVED_PUB" != "$EXISTING_PUB" ]]; then
        printf '✗ 已有公钥文件与私钥不匹配: %s（未修改仓库配置）\n' "${KEY}.pub" >&2
        exit 1
    fi
fi

KEY_QUOTED="'${KEY//\'/\'\\\'\'}'"
SSH_CMD="ssh -i ${KEY_QUOTED} -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -F none"

if [[ ! -e "$REPO_DIR/.git" ]]; then
    if ! GIT_SSH_COMMAND="$SSH_CMD" git clone -- "git@github.com:${USER}/${REPO}.git" "$REPO_DIR"; then
        printf '✗ 克隆失败（已就绪密钥: %s；未写入仓库 core.sshCommand）\n' "$KEY" >&2
        exit 1
    fi
    cd "$REPO_DIR"
    if ! git config core.sshCommand "$SSH_CMD"; then
        printf '✗ 克隆已完成 (%s)，但写入 core.sshCommand 失败\n' "$REPO_DIR" >&2
        exit 1
    fi
else
    cd "$REPO_DIR"
    if ! git config core.sshCommand "$SSH_CMD"; then
        printf '✗ 写入 core.sshCommand 失败（未执行 git pull）\n' >&2
        exit 1
    fi
    if ! git pull; then
        printf '✗ core.sshCommand 已更新 (%s)，但 git pull 失败\n' "$REPO_DIR" >&2
        exit 1
    fi
fi

printf '✓ 仓库 %s 绑定并同步成功（%s）\n' "$REPO" "$REPO_DIR"
