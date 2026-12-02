#!/usr/bin/env bash
#
# server/os/host/modules/network-swap.sh
# Arch Linux x86-64 内核网络调优 (BBR/FQ/缓冲区)、资源上限与 Swap/zram 模块
#

set -Eeuo pipefail

if [[ -z "${HOST_DEFAULT_MANAGED_TAG:-}" ]]; then
    # shellcheck source=server/os/host/_hostlib.sh
    source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/_hostlib.sh"
fi

SWAP_MODE="${SWAP_MODE:-auto}"
SKIP_NETWORK="${SKIP_NETWORK:-0}"
SKIP_SWAP="${SKIP_SWAP:-0}"
SWAP_EXISTING_REASON="${SWAP_EXISTING_REASON:-}"
PLAN_SWAP_MODE="${PLAN_SWAP_MODE:-}"
PLAN_SWAP_DESC="${PLAN_SWAP_DESC:-}"

validate_swap_mode() {
    case "$1" in
        auto|zram|swapfile|none|keep) ;;
        *) fail_usage "无效 --swap 模式: $1（仅支持 auto|zram|swapfile|none|keep）" ;;
    esac
}

inspect_swap_state() {
    local swap_dev f_spec f_file f_vfstype
    SWAP_EXISTING_REASON=""

    # 采集系统当前活动 Swap 设备及 fstab 静态定义
    local active_swaps=()
    if [[ -f /proc/swaps ]]; then
        while read -r swap_dev _ || [[ -n "$swap_dev" ]]; do
            [[ "$swap_dev" == "Filename" ]] && continue
            [[ -n "$swap_dev" ]] && active_swaps+=("$swap_dev")
        done < /proc/swaps
    fi

    local fstab_swaps=()
    if [[ -f /etc/fstab ]]; then
        while read -r f_spec f_file f_vfstype _ || [[ -n "$f_spec" ]]; do
            [[ -z "$f_spec" || "$f_spec" =~ ^# ]] && continue
            if [[ "$f_vfstype" == "swap" || "$f_file" == "swap" ]]; then
                fstab_swaps+=("$f_spec")
            fi
        done < /etc/fstab
    fi

    if (( ${#active_swaps[@]} > 0 )); then
        SWAP_EXISTING_REASON="活动 Swap 已就绪: ${active_swaps[*]}"
        return 0
    fi
    if (( ${#fstab_swaps[@]} > 0 )); then
        SWAP_EXISTING_REASON="/etc/fstab 中已声明 Swap (${fstab_swaps[*]})"
        return 0
    fi
    if [[ -f /etc/systemd/zram-generator.conf.d/zram0.conf ]]; then
        SWAP_EXISTING_REASON="zram-generator 配置已存在"
        return 0
    fi
    return 1
}

validate_swapfile_root_fs() {
    local root_fstype=""
    if ! root_fstype=$(findmnt -no FSTYPE / 2>/dev/null) || [[ -z "$root_fstype" ]]; then
        printf '✗ 无法识别根文件系统类型，停止配置 /swapfile\n' >&2
        return 1
    fi
    case "$root_fstype" in
        btrfs|zfs|bcachefs|overlay|tmpfs)
            printf '✗ 检测到根文件系统为 %s，不支持直接 fallocate + swapon 创建 /swapfile；请选择 zram 或按对应文件系统规范单独配置\n' "$root_fstype" >&2
            return 1
            ;;
    esac
}

collect_swap_plan() {
    local tty_fd="$1"
    if inspect_swap_state; then
        PLAN_SWAP_MODE="keep"
        PLAN_SWAP_DESC="保持现状（${SWAP_EXISTING_REASON}）"
        printf '  ∅ 检测到%s，将保持现状跳过\n' "$SWAP_EXISTING_REASON"
        return 0
    fi

    local total_ram_mb cpu_cores suggest_mode
    total_ram_mb=$(host_mem_total_mib /proc/meminfo)
    cpu_cores=$(nproc 2>/dev/null || echo 1)

    if (( total_ram_mb <= 1024 || cpu_cores <= 1 )); then
        suggest_mode=1
    elif (( total_ram_mb <= 4096 && cpu_cores >= 2 )); then
        suggest_mode=2
    else
        suggest_mode=3
    fi

    printf '  ∘ 硬件信息: %s MB RAM | %s vCPU\n' "$total_ram_mb" "$cpu_cores"
    printf '  模式选项 (推荐 [%s]):\n' "$suggest_mode"
    printf '    1) 经典磁盘 Swapfile (1GB, 低 CPU 开销)\n'
    printf '    2) zram 压缩内存盘 (1/2 内存, zstd, 零磁盘磨损)\n'
    printf '    3) 纯物理内存运行 (不配置 Swap)\n'

    local chosen_mode=""
    while true; do
        if ! read -r -u "$tty_fd" -p "  请选择内存模式 [1-3, 默认 $suggest_mode]: " chosen_mode; then
            printf '\n✗ 未读取到有效的内存模式选择，停止配置 Swap\n' >&2
            return 1
        fi
        chosen_mode="${chosen_mode:-$suggest_mode}"
        case "$chosen_mode" in
            1|2|3) break ;;
            *) printf '  ◊ 输入无效 (%s)，请输入 1、2 或 3\n' "$chosen_mode" >&2 ;;
        esac
    done

    case "$chosen_mode" in
        1)
            validate_swapfile_root_fs || return 1
            PLAN_SWAP_MODE="swapfile"
            PLAN_SWAP_DESC="经典磁盘 Swapfile (1GB)"
            ;;
        2)
            PLAN_SWAP_MODE="zram"
            PLAN_SWAP_DESC="zram 压缩内存盘 (1/2 内存, zstd)"
            ;;
        3)
            PLAN_SWAP_MODE="none"
            PLAN_SWAP_DESC="纯物理内存运行 (不配置 Swap)"
            ;;
    esac
}

configure_network_and_limits() {
    local total_ram_mb buffer_size somaxconn
    local nofile_soft nofile_hard nproc_soft nproc_hard tier_desc
    total_ram_mb=$(host_mem_total_mib /proc/meminfo)

    if (( total_ram_mb <= 1024 )); then
        buffer_size=4194304;  somaxconn=4096;  nofile_soft=4096;  nofile_hard=524288;  nproc_soft=4096;  nproc_hard=65536
        tier_desc="4MB (≤1GB RAM)"
    elif (( total_ram_mb <= 2048 )); then
        buffer_size=8388608;  somaxconn=8192;  nofile_soft=8192;  nofile_hard=524288;  nproc_soft=8192;  nproc_hard=65536
        tier_desc="8MB (1~2GB RAM)"
    elif (( total_ram_mb <= 4096 )); then
        buffer_size=16777216; somaxconn=8192;  nofile_soft=65535; nofile_hard=1048576; nproc_soft=16384; nproc_hard=131072
        tier_desc="16MB (2~4GB RAM)"
    else
        buffer_size=33554432; somaxconn=16384; nofile_soft=65535; nofile_hard=1048576; nproc_soft=32768; nproc_hard=262144
        tier_desc="32MB (>4GB RAM)"
    fi

    atomic_write_file /etc/modules-load.d/tcp_bbr.conf 0644 root:root managed "$(cat <<EOF
$HOST_DEFAULT_MANAGED_TAG
tcp_bbr
EOF
)" || return 1

    atomic_write_file /etc/sysctl.d/99-network.conf 0644 root:root managed "$(cat <<EOF
$HOST_DEFAULT_MANAGED_TAG
# 适配物理内存的精准套接字缓冲区上限 (小内存防 OOM，大内存跑满单流)
net.core.rmem_max = $buffer_size
net.core.wmem_max = $buffer_size
net.ipv4.tcp_rmem = 4096 131072 $buffer_size
net.ipv4.tcp_wmem = 4096 65536 $buffer_size

# 默认 FQ 排队规则 + BBR 拥塞控制
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

# 调大系统连接队列与网卡积压队列
net.core.somaxconn = $somaxconn
net.core.netdev_max_backlog = $somaxconn
net.ipv4.tcp_max_syn_backlog = $somaxconn

# 启用宽松反向路径过滤；关闭火星包日志以避免大量扫描日志
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.default.rp_filter = 2
net.ipv4.conf.all.log_martians = 0
net.ipv4.conf.default.log_martians = 0
EOF
)" || return 1

    atomic_write_file /etc/security/limits.d/99-limits.conf 0644 root:root managed "$(cat <<EOF
$HOST_DEFAULT_MANAGED_TAG
# PAM 用户会话级文件描述符与进程上限 (hard nofile 不低于 systemd 默认 524288)
* soft nofile $nofile_soft
* hard nofile $nofile_hard
* soft nproc  $nproc_soft
* hard nproc  $nproc_hard
EOF
)" || return 1

    if running_kernel_modules_available; then
        modprobe tcp_bbr
        sysctl --system >/dev/null
        printf '  ✓ 内核网络与资源上限已生效 (内存: %s MB | 缓冲区: %s | 队列: %s | nofile: %s/%s)\n' \
            "$total_ram_mb" \
            "$tier_desc" \
            "$(sysctl -n net.core.somaxconn 2>/dev/null || echo "$somaxconn")" \
            "$nofile_soft" \
            "$nofile_hard"
    else
        printf '  ◊ 当前运行内核 (%s) 的模块目录缺失（通常因本次升级了内核），配置已落盘；将在重启进入新内核后生效。\n' "$(uname -r)"
    fi
}

configure_swap() {
    local chosen_mode="${1:-auto}"
    validate_swap_mode "$chosen_mode"

    if [[ "$chosen_mode" == "none" ]]; then
        printf '  ∅ 保持纯物理内存运行，未配置 Swap\n'
        return 0
    fi
    if [[ "$chosen_mode" == "keep" ]] || inspect_swap_state; then
        printf '  ∅ 检测到%s，保持现状跳过\n' "${SWAP_EXISTING_REASON:-已有 Swap}"
        return 0
    fi

    local effective_mode="$chosen_mode"
    [[ "$effective_mode" != "auto" ]] || effective_mode="zram"

    if [[ "$effective_mode" == "swapfile" ]]; then
        printf '  ↦ 配置 1GB 经典磁盘 Swapfile...\n'
        validate_swapfile_root_fs || return 1
        atomic_write_file /etc/sysctl.d/99-memory.conf 0644 root:root managed "$(cat <<EOF
$HOST_DEFAULT_MANAGED_TAG
vm.swappiness = 10
EOF
)" || return 1
        if ! dd if=/dev/null of=/swapfile count=0 conv=excl status=none; then
            printf '✗ 无法新建 /swapfile，请核对该路径及权限。\n' >&2
            return 1
        fi
        chmod 0600 /swapfile
        fallocate -l 1G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=1024 status=none
        mkswap /swapfile >/dev/null
        swapon /swapfile
        # 直接修改系统主配置：向 /etc/fstab 追加 /swapfile 持久化挂载项
        grep -qE '^[[:space:]]*/swapfile[[:space:]]' /etc/fstab 2>/dev/null \
            || printf '/swapfile none swap defaults 0 0\n' >> /etc/fstab
        sysctl -w vm.swappiness=10 >/dev/null
        printf '  ✓ 经典磁盘 Swapfile (1GB) 已激活并持久化\n'
        return 0
    fi

    printf '  ↦ 配置 zram-generator 压缩内存盘...\n'
    local total_ram_mb cpu_cores
    total_ram_mb=$(host_mem_total_mib /proc/meminfo)
    cpu_cores=$(nproc 2>/dev/null || echo 1)

    local zswap_exists=0 zswap_active=0
    if [[ -e /sys/module/zswap/parameters/enabled ]]; then
        zswap_exists=1
        if [[ -r /sys/module/zswap/parameters/enabled ]] && [[ "$(< /sys/module/zswap/parameters/enabled)" == "Y" ]]; then
            zswap_active=1
        fi
    fi
    pacman -S --needed --noconfirm zram-generator

    local zram_swappiness=100
    if (( total_ram_mb > 1024 && total_ram_mb <= 4096 && cpu_cores >= 2 )); then
        zram_swappiness=180
    fi
    atomic_write_file /etc/sysctl.d/99-memory.conf 0644 root:root managed "$(cat <<EOF
$HOST_DEFAULT_MANAGED_TAG
vm.swappiness = $zram_swappiness
vm.page-cluster = 0
EOF
)" || return 1

    if (( zswap_exists )); then
        atomic_write_file /etc/tmpfiles.d/zswap.conf 0644 root:root managed "$(cat <<EOF
$HOST_DEFAULT_MANAGED_TAG
w /sys/module/zswap/parameters/enabled - - - - 0
EOF
)" || return 1
    fi

    atomic_write_file /etc/systemd/zram-generator.conf.d/zram0.conf 0644 root:root managed "$(cat <<EOF
$HOST_DEFAULT_MANAGED_TAG
[zram0]
zram-size = ram / 2
compression-algorithm = zstd
swap-priority = 100
fs-type = swap
EOF
)" || return 1

    local zswap_runtime_disabled=0 rc=0
    if (( zswap_active )); then
        printf '0\n' > /sys/module/zswap/parameters/enabled || rc=$?
        if (( rc != 0 )); then
            printf '✗ 运行时停用 zswap 失败；已保留 /etc/systemd/zram-generator.conf.d/zram0.conf，重跑脚本将跳过已有 Swap 配置，请手工停用 zswap 并激活 dev-zram0.swap\n' >&2
            return "$rc"
        fi
        zswap_runtime_disabled=1
    fi

    if running_kernel_modules_available || [[ -d /sys/module/zram ]]; then
        rc=0
        sysctl -p /etc/sysctl.d/99-memory.conf >/dev/null || rc=$?
        if (( rc == 0 )); then
            systemctl daemon-reload || rc=$?
        fi
        if (( rc == 0 )); then
            systemctl start dev-zram0.swap || rc=$?
        fi
        if (( rc != 0 )); then
            local zswap_note=""
            (( ! zswap_runtime_disabled )) || zswap_note="（运行时 zswap 已被停用）"
            printf '✗ zram 激活或内存参数应用失败%s；已保留 /etc/systemd/zram-generator.conf.d/zram0.conf，重跑脚本将跳过已有 Swap 配置，请手工完成校验并激活 dev-zram0.swap\n' "$zswap_note" >&2
            return "$rc"
        fi
        printf '  ✓ zram 压缩内存盘已激活 (1/2 内存, zstd 算法, swappiness=%s, page-cluster=0)\n' "$zram_swappiness"
    else
        printf '  ◊ 当前运行内核模块目录缺失，zram 与内存参数配置已落盘 (swappiness=%s, page-cluster=0)，将在重启进入新内核后自动激活\n' "$zram_swappiness"
    fi
}

network_swap_usage() {
    cat <<'EOF'
用法: sudo bash server/os/host/modules/network-swap.sh [OPTIONS]

非交互配置 Arch Linux 内核网络参数 (BBR/FQ/缓冲区)、资源上限与 Swap 策略：
  --swap <auto|zram|swapfile|none|keep>  Swap 策略（默认: auto → zram）
  --skip-network                         跳过网络与资源上限配置
  --skip-swap                            跳过 Swap 配置
  -h, --help                             显示帮助并退出
EOF
}

parse_network_swap_args() {
    while (( $# > 0 )); do
        case "$1" in
            -h|--help)
                network_swap_usage
                exit 0
                ;;
            --swap)
                need_opt_val "$1" "$#"
                SWAP_MODE="$2"
                shift 2
                ;;
            --skip-network)
                SKIP_NETWORK=1
                shift
                ;;
            --skip-swap)
                SKIP_SWAP=1
                shift
                ;;
            *)
                fail_usage "未知参数: $1（使用 --help 查看用法）"
                ;;
        esac
    done
    validate_swap_mode "$SWAP_MODE"
}

main() {
    parse_network_swap_args "$@"
    validate_arch_host
    (( EUID == 0 )) || fail "请以 root 或 sudo 运行 network-swap.sh"

    if (( ! SKIP_NETWORK )); then
        configure_network_and_limits
    fi
    if (( ! SKIP_SWAP )); then
        configure_swap "$SWAP_MODE"
    fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
