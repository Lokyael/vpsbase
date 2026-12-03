#!/usr/bin/env bash
#
# server/os/host/modules/github-hosts.sh
# 安装 GitHub520 Hosts 原子更新脚本与 systemd 定时器，并立即执行首次拉取生效
#

set -Eeuo pipefail

if [[ -z "${HOST_DEFAULT_MANAGED_TAG:-}" ]]; then
    # shellcheck source=server/os/host/_hostlib.sh
    source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/_hostlib.sh"
fi

readonly GITHUB_HOSTS_MANAGED_TAG="# managed-by: github-hosts"
readonly DEFAULT_GITHUB520_URL="https://raw.hellogithub.com/hosts"

GITHUB_HOSTS_URL="${GITHUB_HOSTS_URL:-$DEFAULT_GITHUB520_URL}"
GITHUB_HOSTS_FILE="${GITHUB_HOSTS_FILE:-/etc/hosts}"
GITHUB_HOSTS_BIN="${GITHUB_HOSTS_BIN:-/usr/local/bin/sandbox-github-hosts}"
GITHUB_HOSTS_SYSTEMD_DIR="${GITHUB_HOSTS_SYSTEMD_DIR:-/etc/systemd/system}"

github_hosts_usage() {
    cat <<'EOF'
用法: sudo bash server/os/host/modules/github-hosts.sh [OPTIONS]

安装 GitHub520 Hosts 原子更新脚本与 systemd 定时器，并立即执行首次更新：
  --url <URL>                 指定 GitHub520 hosts 源地址（须为 https://，默认: https://raw.hellogithub.com/hosts）
  -h, --help                  显示帮助并退出
EOF
}

parse_github_hosts_args() {
    while (( $# > 0 )); do
        case "$1" in
            -h|--help)
                github_hosts_usage
                exit 0
                ;;
            --url)
                need_opt_val "$1" "$#"
                GITHUB_HOSTS_URL="$2"; shift 2 ;;
            *)
                fail_usage "未知参数: $1（使用 --help 查看用法）" ;;
        esac
    done
    [[ "$GITHUB_HOSTS_URL" == https://* ]] \
        || fail_usage "GitHub520 源地址必须使用 https://: $GITHUB_HOSTS_URL"
}

validate_bash_syntax_tmp() {
    bash -n "$1"
}

render_github_hosts_updater() {
    cat <<'EOF'
#!/usr/bin/env bash
# managed-by: github-hosts
set -Eeuo pipefail

HOSTS_URL="${GITHUB_HOSTS_URL:-https://raw.hellogithub.com/hosts}"
HOSTS_FILE="${GITHUB_HOSTS_FILE:-/etc/hosts}"
BLOCK_BEGIN="# managed-by: github-hosts start"
BLOCK_END="# managed-by: github-hosts end"
SRC_BEGIN="# GitHub520 Host Start"
SRC_END="# GitHub520 Host End"

[[ "$HOSTS_URL" == https://* ]] || {
    printf '✗ GitHub520 源地址必须使用 https://: %s\n' "$HOSTS_URL" >&2
    exit 1
}

if [[ -L "$HOSTS_FILE" ]]; then
    printf '✗ 受控目标不得为符号链接: %s\n' "$HOSTS_FILE" >&2
    exit 1
fi
if [[ -e "$HOSTS_FILE" && ! -f "$HOSTS_FILE" ]]; then
    printf '✗ 受控目标不是普通文件: %s\n' "$HOSTS_FILE" >&2
    exit 1
fi

tmp_raw=$(mktemp)
tmp_block=$(mktemp)
hosts_dir=$(dirname -- "$HOSTS_FILE")
mkdir -p -- "$hosts_dir"
tmp_out=$(mktemp "${hosts_dir}/.${HOSTS_FILE##*/}.XXXXXX")
cleanup() {
    rm -f -- "$tmp_raw" "$tmp_block" "$tmp_out" 2>/dev/null || true
}
trap cleanup EXIT

curl -fsSL --retry 2 --connect-timeout 10 --max-time 20 "$HOSTS_URL" -o "$tmp_raw" || {
    printf '✗ 拉取 GitHub520 hosts 失败: %s\n' "$HOSTS_URL" >&2
    exit 1
}

if ! grep -Fqx -- "$SRC_BEGIN" "$tmp_raw" || ! grep -Fqx -- "$SRC_END" "$tmp_raw"; then
    printf '✗ GitHub520 hosts 缺少起止标记 (%s / %s)\n' "$SRC_BEGIN" "$SRC_END" >&2
    exit 1
fi

# 仅保留合法 IP 与 GitHub 相关域名映射，拒绝其他域名防止源内容污染非目标解析
LC_ALL=C awk -v sb="$SRC_BEGIN" -v se="$SRC_END" '
    function valid_github_host(h) {
        h = tolower(h)
        if (h !~ /^[a-z0-9.-]+$/ || h ~ /^\./ || h ~ /\.\./) return 0
        if (h == "github.com" || h ~ /\.github\.com$/) return 1
        if (h == "githubusercontent.com" || h ~ /\.githubusercontent\.com$/) return 1
        if (h == "githubassets.com" || h ~ /\.githubassets\.com$/) return 1
        if (h == "githubapp.com" || h ~ /\.githubapp\.com$/) return 1
        if (h == "githubstatus.com" || h ~ /\.githubstatus\.com$/) return 1
        if (h == "githubuniverse.com" || h ~ /\.githubuniverse\.com$/) return 1
        if (h == "githubcopilot.com" || h ~ /\.githubcopilot\.com$/) return 1
        if (h == "github.io" || h ~ /\.github\.io$/) return 1
        if (h == "github.dev" || h ~ /\.github\.dev$/) return 1
        if (h == "github.blog" || h ~ /\.github\.blog$/) return 1
        if (h == "github.community" || h ~ /\.github\.community$/) return 1
        if (h == "ghcr.io" || h ~ /\.ghcr\.io$/) return 1
        if (h == "dependabot.com" || h ~ /\.dependabot\.com$/) return 1
        if (h == "github.global.ssl.fastly.net" || h == "github.map.fastly.net") return 1
        return 0
    }
    $0 == sb { in_blk = 1; next }
    $0 == se { in_blk = 0; exit }
    in_blk {
        line = $0
        sub(/\r$/, "", line)
        if (line ~ /^[[:space:]]*(#|$)/) next
        sub(/[[:space:]]*#.*$/, "", line)
        n = split(line, f, /[[:space:]]+/)
        if (n < 2) next
        ip = f[1]
        if (ip !~ /^([0-9]{1,3}\.){3}[0-9]{1,3}$/ && ip !~ /^[0-9a-fA-F:]+$/) next
        kept = ""
        for (i = 2; i <= n; i++) {
            if (valid_github_host(f[i])) {
                kept = (kept == "" ? f[i] : kept " " f[i])
                if (tolower(f[i]) == "github.com") has_main = 1
                total_hosts++
            }
        }
        if (kept != "") print ip "\t" kept
    }
    END {
        if (!has_main || total_hosts < 5) exit 1
    }
' "$tmp_raw" > "$tmp_block" || {
    printf '✗ GitHub520 hosts 校验失败：未提取到足够的合法 GitHub 映射\n' >&2
    exit 1
}

if [[ -f "$HOSTS_FILE" ]]; then
    LC_ALL=C awk -v b="$BLOCK_BEGIN" -v e="$BLOCK_END" -v sb="$SRC_BEGIN" -v se="$SRC_END" '
        $0 == b { skip = 1; next }
        $0 == e { skip = 0; next }
        $0 == sb { skip_src = 1; next }
        $0 == se { skip_src = 0; next }
        !skip && !skip_src {
            buf[++cnt] = $0
        }
        END {
            while (cnt > 0 && buf[cnt] ~ /^[[:space:]]*$/) cnt--
            for (i = 1; i <= cnt; i++) print buf[i]
        }
    ' "$HOSTS_FILE" > "$tmp_out"
fi

if [[ -s "$tmp_out" ]]; then
    printf '\n' >> "$tmp_out"
fi
{
    printf '%s\n' "$BLOCK_BEGIN"
    printf '%s\n' "$SRC_BEGIN"
    cat "$tmp_block"
    printf '%s\n' "$SRC_END"
    printf '%s\n' "$BLOCK_END"
} >> "$tmp_out"

if [[ -f "$HOSTS_FILE" ]] && cmp -s -- "$tmp_out" "$HOSTS_FILE"; then
    printf '✓ GitHub520 hosts 无变化 (%s)\n' "$HOSTS_FILE"
    exit 0
fi

if (( EUID == 0 )); then
    chown root:root -- "$tmp_out"
fi
chmod 0644 -- "$tmp_out"
mv -fT -- "$tmp_out" "$HOSTS_FILE"

if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet systemd-resolved 2>/dev/null; then
    resolvectl flush-caches >/dev/null 2>&1 || true
fi

printf '✓ 已更新 GitHub520 hosts (%s)\n' "$HOSTS_FILE"
EOF
}

install_and_enable_github_hosts() {
    local updater_script
    updater_script=$(render_github_hosts_updater)
    atomic_write_file "$GITHUB_HOSTS_BIN" 0755 root:root managed "$updater_script" validate_bash_syntax_tmp "$GITHUB_HOSTS_MANAGED_TAG"

    # 先强制执行首次拉取与校验；失败时直接阻断，不启用未生效的定时器
    GITHUB_HOSTS_URL="$GITHUB_HOSTS_URL" GITHUB_HOSTS_FILE="$GITHUB_HOSTS_FILE" "$GITHUB_HOSTS_BIN"

    local svc_path="$GITHUB_HOSTS_SYSTEMD_DIR/sandbox-github-hosts.service"
    local timer_path="$GITHUB_HOSTS_SYSTEMD_DIR/sandbox-github-hosts.timer"

    atomic_write_file "$svc_path" 0644 root:root managed "$(cat <<EOF
$GITHUB_HOSTS_MANAGED_TAG
[Unit]
Description=Update GitHub520 entries in /etc/hosts
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
Environment=GITHUB_HOSTS_URL=$GITHUB_HOSTS_URL
ExecStart=$GITHUB_HOSTS_BIN
EOF
)" "" "$GITHUB_HOSTS_MANAGED_TAG"

    atomic_write_file "$timer_path" 0644 root:root managed "$(cat <<EOF
$GITHUB_HOSTS_MANAGED_TAG
[Unit]
Description=Periodically update GitHub520 entries in /etc/hosts

[Timer]
OnBootSec=2min
OnUnitActiveSec=6h
RandomizedDelaySec=10min
Persistent=true

[Install]
WantedBy=timers.target
EOF
)" "" "$GITHUB_HOSTS_MANAGED_TAG"

    systemctl daemon-reload
    systemctl enable --now sandbox-github-hosts.timer >/dev/null
    printf '✓ GitHub520 定时更新已启用 (sandbox-github-hosts.timer, 每 6 小时)\n'
}

main() {
    parse_github_hosts_args "$@"
    validate_arch_host
    (( EUID == 0 )) || fail "请以 root 或 sudo 运行 github-hosts.sh"
    trap host_cleanup_paths EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    install_and_enable_github_hosts
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
