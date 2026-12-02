#!/usr/bin/env bash
#
# server/os/host/_hostlib.sh
# Arch Linux 宿主维护脚本共享基础算子（非独立 CLI 入口）
#

readonly HOST_DEFAULT_REMOTE_BASE="https://raw.githubusercontent.com/Lokyael/vpsbase/main/server/os/host"
readonly HOST_DEFAULT_MANAGED_TAG="# managed-by: archlinux-init"

declare -ga _HOST_CLEANUP_PATHS=()

host_cleanup_paths() {
    local p
    local -a rev=()
    for p in ${_HOST_CLEANUP_PATHS[@]+"${_HOST_CLEANUP_PATHS[@]}"}; do
        rev=("$p" ${rev[@]+"${rev[@]}"})
    done
    for p in ${rev[@]+"${rev[@]}"}; do
        rm -rf -- "$p" 2>/dev/null || true
    done
}

fail() {
    printf '✗ %s\n' "$*" >&2
    exit 1
}

fail_usage() {
    printf '✗ %s\n' "$*" >&2
    exit 2
}

need_opt_val() {
    (( $2 >= 2 )) || fail_usage "缺少 $1 参数值"
}

trim_ws() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

host_mem_total_mib() {
    local meminfo_file="${1:-/proc/meminfo}" total_kb
    total_kb=$(awk '/^MemTotal:/ {print $2}' "$meminfo_file" 2>/dev/null || echo 0)
    printf '%s\n' "$(( total_kb / 1024 ))"
}

host_run_as_user() {
    local user="$1" uid
    shift
    uid=$(id -u "$user")
    sudo -u "$user" \
        PATH=/usr/local/bin:/usr/bin \
        XDG_RUNTIME_DIR="/run/user/$uid" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
        "$@"
}

open_interactive_tty() {
    local fd_var="$1" close_var="$2" err_msg="${3:-未检测到交互终端，请在交互式终端（如 SSH）中执行}"
    local -n _fd_ref="$fd_var" _close_ref="$close_var"
    _fd_ref=""
    _close_ref=0
    if { exec {_fd_ref}</dev/tty; } 2>/dev/null; then
        _close_ref=1
    elif [[ -t 0 ]]; then
        _fd_ref=0
    else
        printf '✗ %s\n' "$err_msg" >&2
        return 1
    fi
}

close_interactive_tty() {
    local fd="$1" close_flag="$2"
    (( close_flag )) && exec {fd}<&- || true
}

require_interactive_tty() {
    local tty_fd="" close_tty=0
    open_interactive_tty tty_fd close_tty "未检测到交互终端，请在交互式终端（如 SSH）中执行" || return 1
    close_interactive_tty "$tty_fd" "$close_tty"
}

validate_arch_host() {
    local machine release=/etc/os-release
    machine=$(uname -m) || return 1
    [[ "$machine" == x86_64 ]] || {
        printf '✗ 仅支持 Arch Linux x86-64，检测到架构：%s\n' "$machine" >&2
        return 1
    }
    if [[ ! -e "$release" && ! -L "$release" ]]; then release=/usr/lib/os-release; fi
    if [[ ! -f "$release" || ! -r "$release" ]] || ! awk '
        /^ID=/ { count++; if ($0 ~ /^ID=(arch|"arch"|\047arch\047)$/) good++ }
        END { exit (count != 1 || good != 1) }
    ' "$release"; then
        printf '✗ 无法确认当前系统是 Arch Linux：%s\n' "$release" >&2
        return 1
    fi
}

running_kernel_modules_available() {
    local kver
    kver=$(uname -r) || return 1
    [[ -d "/usr/lib/modules/$kver" ]]
}

# 解析或按需拉取固定兄弟模块列表（仅当无本地仓库同级模块时从安全 HTTPS 源下载至临时目录）
host_ensure_modules() {
    if [[ "${HOST_REMOTE_MODE:-0}" == "1" && -n "${HOST_ASSET_ROOT:-}" && "${_HOST_REMOTE_CLEANUP_ARMED:-0}" != "1" ]]; then
        _HOST_REMOTE_CLEANUP_ARMED=1
        _HOST_CLEANUP_PATHS+=("$HOST_ASSET_ROOT")
        trap host_cleanup_paths EXIT
    fi
    local remote_base="${HOST_REMOTE_BASE:-$HOST_DEFAULT_REMOTE_BASE}"
    local rel dst dir
    for rel in "$@"; do
        dst="$HOST_ASSET_ROOT/$rel"
        if [[ -f "$dst" ]]; then
            continue
        fi
        [[ "${HOST_REMOTE_MODE:-0}" == "1" ]] || fail "缺少宿主模块文件: $dst"
        [[ "$remote_base" == https://* ]] || fail "远程模块源必须使用 HTTPS: $remote_base"
        dir=$(dirname -- "$dst")
        install -d -m 0755 -- "$dir"
        curl -fsSL --retry 2 --connect-timeout 15 "${remote_base%/}/$rel" -o "$dst" \
            || fail "无法拉取宿主模块: $rel"
        [[ -s "$dst" ]] || fail "拉取的宿主模块为空: $rel"
    done
}

# 统一原子写盘：支持 root 直写或非 root 测试/用户态目录；EUID != 0 且目标不可写时经 sudo 写盘
atomic_write_file() {
    local target="$1" mode="$2" owner="$3" policy="$4" content="$5"
    local validator="${6:-}" managed_tag="${7:-$HOST_DEFAULT_MANAGED_TAG}"
    local dir tmp use_sudo=0

    dir=$(dirname -- "$target")
    if (( EUID != 0 )) && [[ ! -e "$dir" || ! -w "$dir" ]]; then
        use_sudo=1
    fi

    _aw_run() {
        if (( use_sudo )); then
            sudo "$@"
        else
            "$@"
        fi
    }

    if _aw_run test -L "$target"; then
        printf '✗ 受控目标不得为符号链接: %s\n' "$target" >&2
        return 1
    fi
    if _aw_run test -e "$target"; then
        _aw_run test -f "$target" || {
            printf '✗ 受控目标不是普通文件: %s\n' "$target" >&2
            return 1
        }
        if [[ "$policy" == "managed" ]] && ! _aw_run grep -Fqx -- "$managed_tag" "$target"; then
            printf '✗ 目标文件缺少受控标记 (%s)，拒绝覆盖: %s\n' "$managed_tag" "$target" >&2
            return 1
        fi
    fi

    _aw_run install -d -m 0755 -- "$dir" || return 1
    tmp=$(_aw_run mktemp "${dir}/.${target##*/}.XXXXXX") || return 1
    if ! printf '%s\n' "$content" | _aw_run tee "$tmp" >/dev/null; then
        _aw_run rm -f -- "$tmp" 2>/dev/null || true
        return 1
    fi
    if [[ -n "$validator" ]]; then
        if ! "$validator" "$tmp"; then
            _aw_run rm -f -- "$tmp" 2>/dev/null || true
            printf '✗ 受控文件校验失败: %s\n' "$target" >&2
            return 1
        fi
    fi
    local dest="$tmp" unchanged=0
    if _aw_run test -f "$target" && _aw_run cmp -s -- "$tmp" "$target"; then
        dest="$target"
        unchanged=1
    fi
    if (( EUID == 0 || use_sudo )) && [[ -n "$owner" && "$owner" != "-" ]]; then
        _aw_run chown -- "$owner" "$dest" || { _aw_run rm -f -- "$tmp" 2>/dev/null || true; return 1; }
    fi
    _aw_run chmod -- "$mode" "$dest" || { _aw_run rm -f -- "$tmp" 2>/dev/null || true; return 1; }
    if (( unchanged )); then
        _aw_run rm -f -- "$tmp" 2>/dev/null || true
        return 0
    fi
    _aw_run mv -fT -- "$tmp" "$target" || { _aw_run rm -f -- "$tmp" 2>/dev/null || true; return 1; }
}
