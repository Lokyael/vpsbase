#!/usr/bin/env bash
#
# server/os/host/modules/herdr-core.sh
# 安装官方 herdr-core (hc) 至 /usr/local/bin 并配置目标用户 linger + systemd --user 常驻
#

set -Eeuo pipefail

if [[ -z "${HOST_DEFAULT_MANAGED_TAG:-}" ]]; then
    # shellcheck source=server/os/host/_hostlib.sh
    source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/_hostlib.sh"
fi

readonly HERDR_MANAGED_TAG="# managed-by: herdr-core"
readonly DEFAULT_HERDR_RELEASES_URL="https://releases.herdr.dev"

HERDR_TARGET_USER=""
HERDR_VERSION=""
HERDR_FROM=""
HERDR_RELEASES_URL="${HERDR_RELEASES_URL:-$DEFAULT_HERDR_RELEASES_URL}"

herdr_usage() {
    cat <<'EOF'
用法: sudo bash server/os/host/modules/herdr-core.sh --user <NAME> [OPTIONS]

安装官方 herdr-core (hc) 并为指定非 root 用户配置 systemd --user 常驻：
  --user <NAME>               目标非 root 用户名（必填）
  --version <X.Y.Z>           指定 herdr-core 版本（默认追新读取 latest.json）
  --from <PATH>               从本地二进制或 .tar.gz 安装（离线/兜底）
  --releases-url <URL>        覆盖发布源基址（须为 https://，默认: https://releases.herdr.dev）
  -h, --help                  显示帮助并退出
EOF
}

parse_herdr_args() {
    while (( $# > 0 )); do
        case "$1" in
            -h|--help)
                herdr_usage
                exit 0
                ;;
            --user)
                need_opt_val "$1" "$#"
                HERDR_TARGET_USER="$2"; shift 2 ;;
            --version)
                need_opt_val "$1" "$#"
                HERDR_VERSION="$2"; shift 2 ;;
            --from)
                need_opt_val "$1" "$#"
                HERDR_FROM="$2"; shift 2 ;;
            --releases-url)
                need_opt_val "$1" "$#"
                HERDR_RELEASES_URL="${2%/}"; shift 2 ;;
            *)
                fail_usage "未知参数: $1（使用 --help 查看用法）" ;;
        esac
    done
    [[ -n "$HERDR_TARGET_USER" && "$HERDR_TARGET_USER" != "root" ]] \
        || fail_usage "必须指定有效的非 root --user"
}

extract_herdr_release_meta() {
    local manifest_file="$1"
    jq -e -r '.targets["linux-x86_64"] | "\(.url)\t\(.sha256)"' "$manifest_file" 2>/dev/null
}

install_herdr_binary_pair() {
    local bin_src="$1"
    [[ -f "$bin_src" ]] || fail "找不到 herdr-core 二进制文件: $bin_src"
    install -d -m 0755 /usr/local/bin
    install -m 0755 -o root -g root -- "$bin_src" /usr/local/bin/herdr-core
    ln -sfn herdr-core /usr/local/bin/hc
}

install_herdr_tarball() {
    local archive="$1" work_dir="$2" extracted_bin
    tar -xzf "$archive" -C "$work_dir"
    extracted_bin=$(find "$work_dir" -maxdepth 3 -type f -name 'herdr-core' | head -n 1)
    [[ -n "$extracted_bin" ]] || fail "压缩包内未找到 herdr-core: $archive"
    install_herdr_binary_pair "$extracted_bin"
}

install_herdr_core_from_local() {
    local src="$1" tmp_dir
    [[ -e "$src" ]] || fail "本地路径不存在: $src"
    if [[ "$src" == *.tar.gz || "$src" == *.tgz ]]; then
        tmp_dir=$(mktemp -d)
        _HOST_CLEANUP_PATHS+=("$tmp_dir")
        install_herdr_tarball "$src" "$tmp_dir"
    else
        install_herdr_binary_pair "$src"
    fi
}

install_herdr_core_from_release() {
    local manifest_url tmp_dir meta url expected_sha actual_sha archive
    [[ "$HERDR_RELEASES_URL" == https://* ]] \
        || fail "herdr-core 发布源必须使用 https://: $HERDR_RELEASES_URL"

    if [[ -n "$HERDR_VERSION" ]]; then
        manifest_url="${HERDR_RELEASES_URL}/core/${HERDR_VERSION}/manifest.json"
    else
        manifest_url="${HERDR_RELEASES_URL}/core/latest.json"
    fi

    tmp_dir=$(mktemp -d)
    _HOST_CLEANUP_PATHS+=("$tmp_dir")
    curl -fsSL --retry 2 --connect-timeout 15 "$manifest_url" -o "$tmp_dir/manifest.json" \
        || fail "无法拉取 herdr-core 清单: $manifest_url"
    meta=$(extract_herdr_release_meta "$tmp_dir/manifest.json") \
        || fail "herdr-core 清单缺少 linux-x86_64 目标字段: $manifest_url"
    url="${meta%%$'\t'*}"
    expected_sha="${meta#*$'\t'}"
    [[ "$url" == https://* && "$expected_sha" =~ ^[0-9a-fA-F]{64}$ ]] \
        || fail "herdr-core 清单字段无效 (须为 https:// URL 与 64 位 SHA-256)"

    archive="$tmp_dir/herdr-core.tar.gz"
    curl -fsSL --retry 2 --connect-timeout 15 "$url" -o "$archive" \
        || fail "下载 herdr-core 失败: $url"
    actual_sha=$(sha256sum "$archive" | awk '{ print $1 }')
    [[ "${actual_sha,,}" == "${expected_sha,,}" ]] \
        || fail "herdr-core SHA-256 校验失败 (got=$actual_sha, want=$expected_sha)"

    install_herdr_tarball "$archive" "$tmp_dir"
}

install_and_enable_herdr_core() {
    if [[ -n "$HERDR_FROM" ]]; then
        install_herdr_core_from_local "$HERDR_FROM"
    else
        install_herdr_core_from_release
    fi

    local ver home_dir uid user_unit_dir
    ver=$(/usr/local/bin/hc --version) || fail "herdr-core 安装后不可执行"
    home_dir=$(getent passwd "$HERDR_TARGET_USER" | cut -d: -f6)
    [[ -n "$home_dir" && -d "$home_dir" ]] || fail "无法定位目标用户家目录: $HERDR_TARGET_USER"
    uid=$(id -u "$HERDR_TARGET_USER")
    user_unit_dir="$home_dir/.config/systemd/user"

    loginctl enable-linger "$HERDR_TARGET_USER"
    systemctl start "user@${uid}.service"
    install -d -m 0755 -o "$HERDR_TARGET_USER" -g "$HERDR_TARGET_USER" -- \
        "$home_dir/.config" "$home_dir/.config/systemd" "$user_unit_dir" "$user_unit_dir/default.target.wants"

    atomic_write_file "$user_unit_dir/herdr-core.service" 0644 "$HERDR_TARGET_USER:$HERDR_TARGET_USER" managed "$(cat <<EOF
$HERDR_MANAGED_TAG
[Unit]
Description=herdr-core persistent interactive terminal daemon
After=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/herdr-core serve
Restart=on-failure
RestartSec=2
KillMode=process
Environment=TERM=xterm-256color

[Install]
WantedBy=default.target
EOF
)" "" "$HERDR_MANAGED_TAG"
    ln -sfn ../herdr-core.service "$user_unit_dir/default.target.wants/herdr-core.service"
    chown -h "$HERDR_TARGET_USER:$HERDR_TARGET_USER" "$user_unit_dir/default.target.wants/herdr-core.service"

    host_run_as_user "$HERDR_TARGET_USER" systemctl --user daemon-reload
    host_run_as_user "$HERDR_TARGET_USER" systemctl --user restart herdr-core.service
    host_run_as_user "$HERDR_TARGET_USER" hc server status >/dev/null
    printf '✓ herdr-core 已安装并由 systemd --user 常驻托管 (%s)\n' "$ver"
}

main() {
    parse_herdr_args "$@"
    validate_arch_host
    (( EUID == 0 )) || fail "请以 root 或 sudo 运行 herdr-core.sh"
    trap host_cleanup_paths EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    install_and_enable_herdr_core
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
