#!/usr/bin/env bash
# server/os/reinstall/vps-wipe.sh - VPS 退租前本地隐私清理与整盘头部抹除脚本（不可逆，尽力而为）。

set -Eeuo pipefail

show_help() {
    cat <<'EOF'
用法:
  vps-wipe.sh [选项]

选项:
  -f, --force        跳过交互式确认，须同时通过 --disk 显式指定目标整盘（高危，慎用）
  -d, --disk <设备>  显式指定待抹除的底层整盘设备（例如 /dev/vda、/dev/nvme0n1）
  -h, --help         显示此帮助信息

说明:
  本脚本用于退租前本地隐私清理，不能替代云服务商控制台销毁实例（Destroy / Terminate），
  亦无法独立保证清除底层存储精简置备副本或服务商快照。

示例:
  bash vps-wipe.sh
  bash vps-wipe.sh --disk /dev/vda --force
EOF
}

FORCE=0
TARGET_DISK=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        -f|--force)
            FORCE=1
            shift
            ;;
        -d|--disk)
            [[ $# -ge 2 ]] || { printf '✗ %s\n' '--disk 需要指定设备路径' >&2; exit 1; }
            TARGET_DISK="$2"
            shift 2
            ;;
        -h|--help)
            show_help
            exit 0
            ;;
        *)
            printf '✗ 未知参数: %s\n' "$1" >&2
            show_help >&2
            exit 1
            ;;
    esac
done

if [[ $EUID -ne 0 ]]; then
    printf '✗ %s\n' '必须以 root 权限执行此脚本。' >&2
    exit 1
fi

resolve_root_disk() {
    local src pk devtype
    src=$(findmnt -nvo SOURCE / 2>/dev/null || df -P / 2>/dev/null | awk 'NR==2 {print $1}')
    [[ -n "$src" ]] || return 1
    src=$(readlink -f "$src" 2>/dev/null || printf '%s' "$src")
    [[ -b "$src" ]] || return 1

    if command -v lsblk >/dev/null 2>&1; then
        pk=$(lsblk -ndo PKNAME "$src" 2>/dev/null | head -n 1 || true)
        if [[ -n "$pk" ]]; then
            devtype=$(lsblk -ndo TYPE "/dev/$pk" 2>/dev/null || true)
            [[ "$devtype" == "disk" ]] || return 1
            printf '/dev/%s\n' "$pk"
            return 0
        fi
        if [[ "$(lsblk -ndo TYPE "$src" 2>/dev/null || true)" == "disk" ]]; then
            printf '%s\n' "$src"
            return 0
        fi
        return 1
    fi

    if [[ "$src" =~ ^(/dev/nvme[0-9]+n[0-9]+)p[0-9]+$ ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
        return 0
    elif [[ "$src" =~ ^(/dev/[a-z]+)[0-9]+$ ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
        return 0
    elif [[ "$src" =~ ^(/dev/mmcblk[0-9]+)p[0-9]+$ ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
        return 0
    fi
    return 1
}

if [[ $FORCE -eq 1 && -z "$TARGET_DISK" ]]; then
    printf '✗ %s\n' '使用 --force 时必须同时通过 --disk 显式指定目标整盘设备。' >&2
    exit 1
fi

if [[ -n "$TARGET_DISK" && ( -L "$TARGET_DISK" || ! -b "$TARGET_DISK" ) ]]; then
    printf '✗ 指定的目标磁盘设备不存在或不是块设备: %s\n' "$TARGET_DISK" >&2
    exit 1
fi

ROOT_DISK=""
if ROOT_DISK=$(resolve_root_disk); then :; else ROOT_DISK=""; fi

if [[ -z "$ROOT_DISK" ]]; then
    printf '✗ %s\n' '无法探测根文件系统所在的底层整盘设备，拒绝在无法核对归属时执行本地清理与盘头抹除。' >&2
    exit 1
fi

if [[ -z "$TARGET_DISK" ]]; then
    TARGET_DISK="$ROOT_DISK"
fi

if [[ -L "$TARGET_DISK" || ! -b "$TARGET_DISK" ]]; then
    printf '✗ 指定的目标磁盘设备不存在或不是块设备: %s\n' "$TARGET_DISK" >&2
    exit 1
fi

if command -v lsblk >/dev/null 2>&1; then
    target_type=$(lsblk -ndo TYPE "$TARGET_DISK" 2>/dev/null || true)
    if [[ "$target_type" != "disk" ]]; then
        printf '✗ 目标设备 %s 类型为 %s，必须是整盘 (disk): 拒绝执行\n' "$TARGET_DISK" "${target_type:-unknown}" >&2
        exit 1
    fi
fi

if [[ "$TARGET_DISK" != "$ROOT_DISK" ]]; then
    printf '✗ 指定的目标磁盘 (%s) 与根文件系统所在整盘 (%s) 不一致，拒绝跨盘清理。\n' "$TARGET_DISK" "$ROOT_DISK" >&2
    exit 1
fi

cat <<EOF

◊ 高危警告：VPS 退租前本地隐私清理与整盘头部抹除（不可逆）
目标整盘设备: $TARGET_DISK
将依次执行：
  1. 停用 Swap 并粉碎本地凭据、SSH 密钥、Shell 历史、用户数据与系统日志；
  2. 对根分区未分配空闲空间尽力填零并同步落盘；
  3. 抹除目标整盘前 200MB（分区表、引导代码与超级块）。
注意：仍须在云服务商控制台执行实例销毁（Destroy / Terminate），以回收底层存储与快照。

EOF

if [[ $FORCE -ne 1 ]]; then
    if [[ ! -t 0 ]]; then
        printf '✗ %s\n' '非交互式终端且未指定 --force，已阻断退出以防误操作。' >&2
        exit 1
    fi

    printf '若确认执行上述不可逆操作，请输入大写 "DESTROY" 并回车: '
    read -r confirm
    if [[ "$confirm" != "DESTROY" ]]; then
        printf '◊ %s\n' '已取消操作，未对系统做出任何修改。'
        exit 0
    fi
fi

printf '\n↦ [1/3] 停用 Swap 并粉碎关键凭据、历史与业务数据...\n'
WIPE_WARNINGS=0
record_warn() {
    printf '◊ 警告: %s\n' "$*" >&2
    WIPE_WARNINGS=$(( WIPE_WARNINGS + 1 ))
}

swapoff -a 2>/dev/null || true

wipe_path() {
    local p="$1"
    [[ -e "$p" || -L "$p" ]] || return 0
    if [[ -L "$p" ]]; then
        rm -f -- "$p" || record_warn "无法删除符号链接: $p"
        return 0
    fi
    [[ -f "$p" ]] || return 0
    if command -v shred >/dev/null 2>&1; then
        if ! shred -u -z -- "$p" 2>/dev/null; then
            rm -f -- "$p" 2>/dev/null || record_warn "无法粉碎或删除文件: $p"
        fi
    else
        local sz
        sz=$(wc -c < "$p" 2>/dev/null || printf '0')
        if [[ "$sz" -gt 0 ]]; then
            head -c "$sz" /dev/zero > "$p" 2>/dev/null || record_warn "无法覆写文件内容: $p"
        fi
        rm -f -- "$p" 2>/dev/null || record_warn "无法删除文件: $p"
    fi
}

shopt -s nullglob dotglob
for f in /etc/shadow /etc/gshadow /etc/shadow- /etc/gshadow- /etc/passwd- /etc/group- \
         /etc/ssh/ssh_host_* /root/.ssh/* /home/*/.ssh/* \
         /root/.bash_history /home/*/.bash_history /root/.zsh_history /home/*/.zsh_history \
         /root/.lesshst /home/*/.lesshst /swapfile; do
    wipe_path "$f"
done
shopt -u nullglob dotglob

# 保留系统核心命令与动态库，确保后续 dd 与 sync 正常执行
rm -rf -- /home/* /root/* /opt/* /srv/* /tmp/* /var/tmp/* 2>/dev/null || record_warn "部分业务/用户目录未能完全清除"
rm -rf -- /var/lib/containers /var/lib/docker /var/lib/mysql /var/lib/postgresql /var/lib/redis 2>/dev/null || record_warn "部分容器/数据库目录未能完全清除"
if command -v apt-get >/dev/null 2>&1; then apt-get clean 2>/dev/null || true
elif command -v pacman >/dev/null 2>&1; then pacman -Scc --noconfirm 2>/dev/null || true
elif command -v dnf >/dev/null 2>&1; then dnf clean all 2>/dev/null || true
fi
if command -v journalctl >/dev/null 2>&1; then
    journalctl --rotate 2>/dev/null && journalctl --vacuum-time=1s 2>/dev/null || true
fi
rm -rf -- /var/log/* 2>/dev/null || record_warn "部分系统日志未能完全清除"

printf '↦ [2/3] 对根分区未分配空间尽力填零...\n'
dd if=/dev/zero of=/zero.fill bs=4M status=progress 2>/dev/null || true
if [[ ! -e /zero.fill ]]; then
    record_warn "未能创建 /zero.fill，未分配空间填零可能未执行"
fi
sync || record_warn "填零后 sync 返回非零"
rm -f -- /zero.fill || record_warn "无法清理临时填零文件 /zero.fill"
sync || true

printf '\n↦ [3/3] 抹除磁盘头部前 200MB: %s ...\n' "$TARGET_DISK"
if ! dd if=/dev/zero of="$TARGET_DISK" bs=1M count=200 conv=fsync; then
    printf '✗ 磁盘头部抹除失败 (%s)，本地状态可能部分残留（警告计数: %d）。\n' "$TARGET_DISK" "$WIPE_WARNINGS" >&2
    exit 1
fi

if (( WIPE_WARNINGS > 0 )); then
    printf '\n◊ 磁盘头部已抹除 (%s)，但前序清理存在 %d 项警告；请立即前往云服务商控制台删除实例（Destroy / Terminate）。\n' "$TARGET_DISK" "$WIPE_WARNINGS" >&2
    exit 1
fi

printf '\n✓ 本地隐私清理与磁盘头部抹除完成（%s）；请立即前往云服务商控制台删除实例（Destroy / Terminate）。\n' "$TARGET_DISK"
