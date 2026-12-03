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

HOST_MIRRORLIST_PATH="${HOST_MIRRORLIST_PATH:-/etc/pacman.d/mirrorlist}"
MIRROR_MAX_LATENCY_MS="${MIRROR_MAX_LATENCY_MS:-500}"
MIRROR_MIN_SPEED_KIB="${MIRROR_MIN_SPEED_KIB:-1024}"
MIRROR_STAGE2_TOP="${MIRROR_STAGE2_TOP:-5}"
MIRROR_TOP_COUNT="${MIRROR_TOP_COUNT:-3}"

PLAN_MIRROR_MODE="${PLAN_MIRROR_MODE:-keep}"
PLAN_MIRROR_DESC="${PLAN_MIRROR_DESC:-保持当前 mirrorlist}"
PLAN_MIRROR_WARNINGS="${PLAN_MIRROR_WARNINGS:-}"
declare -ga PLAN_MIRROR_SERVERS=()

# 内置常用 Arch Linux HTTPS 预设镜像池
readonly -a HOST_PRESET_MIRRORS=(
    'https://fastly.mirror.pkgbuild.com/$repo/os/$arch'
    'https://geo.mirror.pkgbuild.com/$repo/os/$arch'
    'https://mirror.rackspace.com/archlinux/$repo/os/$arch'
    'https://mirrors.kernel.org/archlinux/$repo/os/$arch'
    'https://mirror.fcix.net/archlinux/$repo/os/$arch'
    'https://mirror.leaseweb.net/archlinux/$repo/os/$arch'
    'https://mirrors.tencentyun.com/archlinux/$repo/os/$arch'
    'https://mirrors.cloud.tencent.com/archlinux/$repo/os/$arch'
    'https://mirrors.aliyun.com/archlinux/$repo/os/$arch'
    'https://repo.huaweicloud.com/archlinux/$repo/os/$arch'
    'https://mirrors.tuna.tsinghua.edu.cn/archlinux/$repo/os/$arch'
    'https://mirrors.ustc.edu.cn/archlinux/$repo/os/$arch'
    'https://mirror.nju.edu.cn/archlinux/$repo/os/$arch'
    'https://mirrors.bfsu.edu.cn/archlinux/$repo/os/$arch'
    'https://mirror.sjtu.edu.cn/archlinux/$repo/os/$arch'
)

read_current_mirrorlist_primary() {
    local mirror_file="${1:-$HOST_MIRRORLIST_PATH}"
    [[ -f "$mirror_file" && -r "$mirror_file" && ! -L "$mirror_file" ]] || return 1
    LC_ALL=C awk '
        /^[[:space:]]*Server[[:space:]]*=/ {
            line = $0
            sub(/^[[:space:]]*Server[[:space:]]*=[[:space:]]*/, "", line)
            sub(/[[:space:]]*(#.*)?$/, "", line)
            if (line != "") {
                if (first == "") first = line
                count++
            }
        }
        END {
            if (count == 0) exit 1
            if (count > 1) printf "%s (共 %d 条启用)\n", first, count
            else printf "%s\n", first
        }
    ' "$mirror_file"
}

mirror_url_to_probe_target() {
    local template="$1" repo="$2" filename="$3" url
    [[ "$template" == https://* && "$template" == *'$repo'* && "$template" == *'$arch'* ]] || return 1
    url="${template//\$repo/$repo}"
    url="${url//\$arch/x86_64}"
    printf '%s/%s\n' "${url%/}" "$filename"
}

probe_mirror_latency() {
    local template="$1" probe_url out http_code ttfb size_dl latency_ms
    probe_url=$(mirror_url_to_probe_target "$template" core core.db) || return 1
    out=$(LC_ALL=C curl -fsSL --connect-timeout 2 --max-time 3 -o /dev/null \
        -w '%{http_code} %{time_starttransfer} %{size_download}' "$probe_url" 2>/dev/null) || return 1
    read -r http_code ttfb size_dl _ <<< "$out"
    [[ "$http_code" == "200" && "${size_dl:-0}" =~ ^[0-9]+$ ]] && (( size_dl > 0 )) || return 1
    latency_ms=$(LC_ALL=C awk -v t="$ttfb" 'BEGIN { ms = int(t * 1000 + 0.5); if (ms < 1) ms = 1; print ms }')
    printf '%s\t%s\n' "$latency_ms" "$template"
}

probe_mirror_bandwidth() {
    local template="$1" latency_ms="$2" probe_url out rc=0 http_code ttfb speed_bps size_dl speed_kib
    probe_url=$(mirror_url_to_probe_target "$template" extra extra.db) || return 1
    out=$(LC_ALL=C curl -sS --range 0-1048575 --connect-timeout 3 --max-time 4 -o /dev/null \
        -w '%{http_code} %{time_starttransfer} %{speed_download} %{size_download}' "$probe_url" 2>/dev/null) || rc=$?
    (( rc == 0 || rc == 28 )) || return 1
    read -r http_code ttfb speed_bps size_dl _ <<< "$out"
    [[ "$http_code" == "200" || "$http_code" == "206" ]] || return 1
    [[ "${size_dl:-0}" =~ ^[0-9]+$ ]] && (( size_dl >= 1024 )) || return 1
    speed_kib=$(LC_ALL=C awk -v s="$speed_bps" 'BEGIN { k = int(s / 1024 + 0.5); if (k < 0) k = 0; print k }')
    printf '%s\t%s\t%s\n' "$speed_kib" "$latency_ms" "$template"
}

rank_mirror_candidates() {
    local -a candidates=("$@")
    (( ${#candidates[@]} > 0 )) || {
        printf '  ✗ 候选镜像列表为空\n' >&2
        return 1
    }

    local tmp_dir idx pid
    local -a pids=() stage1_lines=() stage2_lines=() ranked_lines=()
    tmp_dir=$(mktemp -d) || return 1

    printf '  ∘ [1/2] 并发探测 %d 个预设镜像延时...\n' "${#candidates[@]}"
    for idx in "${!candidates[@]}"; do
        (
            local line
            if line=$(probe_mirror_latency "${candidates[$idx]}"); then
                printf '%s\n' "$line" > "$tmp_dir/$idx.ok"
            fi
        ) &
        pids+=("$!")
        if (( ${#pids[@]} >= 8 )); then
            wait "${pids[0]}" || true
            pids=("${pids[@]:1}")
        fi
    done
    for pid in ${pids[@]+"${pids[@]}"}; do
        wait "$pid" || true
    done

    local sorted_stage1=""
    sorted_stage1=$(cat "$tmp_dir"/*.ok 2>/dev/null | LC_ALL=C sort -t$'\t' -k1,1n | head -n "$MIRROR_STAGE2_TOP" || true)
    rm -rf -- "$tmp_dir" 2>/dev/null || true

    if [[ -z "$sorted_stage1" ]]; then
        printf '  ✗ 未检测到可达的 HTTPS 镜像源（请检查网络连通性或保持当前 mirrorlist）\n' >&2
        return 1
    fi
    while IFS= read -r line; do
        [[ -n "$line" ]] && stage1_lines+=("$line")
    done <<< "$sorted_stage1"

    local i=0 total_s2="${#stage1_lines[@]}" lat url bw_line
    for line in "${stage1_lines[@]}"; do
        i=$(( i + 1 ))
        IFS=$'\t' read -r lat url <<< "$line"
        printf '  ∘ [2/2] 带宽测速 (%d/%d): %s\n' "$i" "$total_s2" "$url"
        if bw_line=$(probe_mirror_bandwidth "$url" "$lat"); then
            stage2_lines+=("$bw_line")
        fi
    done

    if (( ${#stage2_lines[@]} == 0 )); then
        printf '  ✗ 候选镜像带宽测速均失败，请重试或保持当前 mirrorlist\n' >&2
        return 1
    fi

    local sorted_stage2
    sorted_stage2=$(printf '%s\n' "${stage2_lines[@]}" | LC_ALL=C sort -t$'\t' -k1,1nr -k2,2n)
    while IFS= read -r line; do
        [[ -n "$line" ]] && ranked_lines+=("$line")
    done <<< "$sorted_stage2"

    PLAN_MIRROR_SERVERS=()
    PLAN_MIRROR_WARNINGS=""
    local best_speed="" best_lat="" best_url="" spd mark="" rank=0
    printf '  ∘ 镜像测速排序结果（取前 %d 名写入 mirrorlist）:\n' "$MIRROR_TOP_COUNT"
    for line in "${ranked_lines[@]}"; do
        rank=$(( rank + 1 ))
        IFS=$'\t' read -r spd lat url <<< "$line"
        if (( rank == 1 )); then
            best_speed="$spd"
            best_lat="$lat"
            best_url="$url"
        fi
        if (( rank <= MIRROR_TOP_COUNT )); then
            PLAN_MIRROR_SERVERS+=("$url")
            mark=" [入选]"
        else
            mark=""
        fi
        printf '    %d) %s (延时: %s ms | 速率: %s KiB/s)%s\n' "$rank" "$url" "$lat" "$spd" "$mark"
    done

    if (( best_lat > MIRROR_MAX_LATENCY_MS || best_speed < MIRROR_MIN_SPEED_KIB )); then
        PLAN_MIRROR_WARNINGS="最优镜像 (${best_lat} ms, ${best_speed} KiB/s) 未达建议阈值 (<= ${MIRROR_MAX_LATENCY_MS} ms 且 >= ${MIRROR_MIN_SPEED_KIB} KiB/s)；可能是当前 VPS 自身带宽或网络受限，仍按排序写入前 ${#PLAN_MIRROR_SERVERS[@]} 名，请装配后自行排查"
        printf '  ◊ 警告: %s\n' "$PLAN_MIRROR_WARNINGS" >&2
    fi

    PLAN_MIRROR_DESC="预设镜像优选 Top ${#PLAN_MIRROR_SERVERS[@]}（主镜像: ${best_url}, ${best_lat} ms, ${best_speed} KiB/s）"
    if [[ -n "$PLAN_MIRROR_WARNINGS" ]]; then
        PLAN_MIRROR_DESC="${PLAN_MIRROR_DESC} [低于阈值警告]"
    fi
}

collect_mirror_plan() {
    local tty_fd="$1" current_mirror="" choice=""
    current_mirror=$(read_current_mirrorlist_primary || true)

    printf '  ∘ 当前 mirrorlist 主镜像: %s\n' "${current_mirror:-未检测到启用镜像}"

    while true; do
        if ! read -r -u "$tty_fd" -p "  是否测速内置预设镜像池并更新 mirrorlist（Top ${MIRROR_TOP_COUNT}）？[y/N，回车保持当前]: " choice; then
            printf '\n✗ 未读取到镜像源策略选择，停止执行\n' >&2
            return 1
        fi
        choice=$(trim_ws "$choice")
        case "${choice:-n}" in
            n|N)
                PLAN_MIRROR_MODE="keep"
                PLAN_MIRROR_SERVERS=()
                PLAN_MIRROR_WARNINGS=""
                if [[ -n "$current_mirror" ]]; then
                    PLAN_MIRROR_DESC="保持当前 mirrorlist (${current_mirror})"
                else
                    PLAN_MIRROR_DESC="保持当前 mirrorlist"
                fi
                return 0
                ;;
            y|Y)
                if rank_mirror_candidates "${HOST_PRESET_MIRRORS[@]}"; then
                    PLAN_MIRROR_MODE="preset"
                    return 0
                fi
                ;;
            *)
                printf '  ◊ 输入无效 (%s)，请输入 y 或 n（回车保持当前）\n' "$choice" >&2
                ;;
        esac
    done
}

apply_mirror_plan() {
    local managed_tag="${1:-$HOST_DEFAULT_MANAGED_TAG}"
    if [[ "${PLAN_MIRROR_MODE:-keep}" == "keep" || ${#PLAN_MIRROR_SERVERS[@]} -eq 0 ]]; then
        return 0
    fi
    local content="$managed_tag" srv
    for srv in "${PLAN_MIRROR_SERVERS[@]}"; do
        content+=$'\n'"Server = $srv"
    done
    atomic_write_file "$HOST_MIRRORLIST_PATH" 0644 root:root takeover "$content" "" "$managed_tag"
    printf '  ✓ 已更新 Pacman 镜像源 (%s，共 %d 条)\n' "$HOST_MIRRORLIST_PATH" "${#PLAN_MIRROR_SERVERS[@]}"
}
