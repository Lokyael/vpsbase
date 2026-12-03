#!/usr/bin/env bash
#
# server/os/host/archlinux-init.sh
# Arch Linux 基础环境初始化与扩展工具链选配入口
#

set -Eeuo pipefail

HOST_SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
if [[ -z "${HOST_ASSET_ROOT:-}" && -f "$HOST_SCRIPT_DIR/_hostlib.sh" ]]; then
    HOST_ASSET_ROOT="$HOST_SCRIPT_DIR"
fi

ensure_host_assets() {
    if [[ -n "${HOST_ASSET_ROOT:-}" && -f "$HOST_ASSET_ROOT/_hostlib.sh" ]] && declare -F atomic_write_file >/dev/null 2>&1; then
        return 0
    fi
    if [[ -z "${HOST_ASSET_ROOT:-}" || ! -f "$HOST_ASSET_ROOT/_hostlib.sh" ]]; then
        local remote_base="${HOST_REMOTE_BASE:-https://raw.githubusercontent.com/Lokyael/vpsbase/main/server/os/host}"
        [[ "$remote_base" == https://* ]] || { printf '✗ 远程模块源必须使用 HTTPS: %s\n' "$remote_base" >&2; return 1; }
        HOST_ASSET_ROOT=$(mktemp -d) || return 1
        HOST_REMOTE_MODE=1
        curl -fsSL --retry 2 --connect-timeout 15 "${remote_base%/}/_hostlib.sh" -o "$HOST_ASSET_ROOT/_hostlib.sh" \
            || { rm -rf -- "$HOST_ASSET_ROOT"; printf '✗ 无法拉取宿主基础库 _hostlib.sh\n' >&2; return 1; }
    fi
    # shellcheck source=server/os/host/_hostlib.sh
    source "$HOST_ASSET_ROOT/_hostlib.sh"
    host_ensure_modules "modules/network-swap.sh" "modules/optional-tools.sh"
    # shellcheck source=server/os/host/modules/network-swap.sh
    source "$HOST_ASSET_ROOT/modules/network-swap.sh"
    # shellcheck source=server/os/host/modules/optional-tools.sh
    source "$HOST_ASSET_ROOT/modules/optional-tools.sh"
}

if [[ -n "${HOST_ASSET_ROOT:-}" && -f "$HOST_ASSET_ROOT/_hostlib.sh" ]]; then
    ensure_host_assets
fi

PLAN_HOSTNAME=""
PLAN_HOSTNAME_SET=0
PLAN_OPTIONAL_CHOICE=""
PLAN_OPTIONAL_DESC="跳过"

validate_user_environment() {
    local user_name expected_home
    user_name=$(id -un) || return 1
    [[ "$user_name" != "root" ]] || {
        printf '✗ 请以具备 sudo 权限的普通用户执行，禁止直接以 root 执行\n' >&2
        return 1
    }
    IFS=: read -r _ _ _ _ _ expected_home _ < <(getent passwd "$user_name") || {
        printf '✗ 无法查询当前用户的系统家目录\n' >&2
        return 1
    }
    [[ -n "$expected_home" && "$HOME" == "$expected_home" ]] || {
        printf '✗ HOME 环境变量 (%s) 与系统家目录 (%s) 不一致\n' "$HOME" "$expected_home" >&2
        return 1
    }
    cd "$expected_home" || return 1
    id -nG "$user_name" | tr ' ' '\n' | grep -Fxq wheel || {
        printf '✗ 当前用户不在 wheel 组\n' >&2
        return 1
    }
}

collect_hostname_plan() {
    local tty_fd="$1" current_host input_host=""
    current_host=$(hostnamectl hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || true)
    if ! read -r -u "$tty_fd" -p "主机名 (Hostname) [当前: ${current_host:-未知}，回车保持]: " input_host; then
        printf '\n✗ 未读取到有效的主机名输入，停止初始化\n' >&2
        return 1
    fi
    if [[ -n "$input_host" ]]; then
        PLAN_HOSTNAME="$input_host"
        PLAN_HOSTNAME_SET=1
    else
        [[ -n "$current_host" ]] || {
            printf '✗ 无法读取当前主机名，请输入明确的新主机名\n' >&2
            return 1
        }
        PLAN_HOSTNAME="$current_host"
        PLAN_HOSTNAME_SET=0
    fi
}

collect_optional_plan() {
    local tty_fd="$1"

    printf '\n======================================================\n'
    printf '       可选扩展与工具链选配 (回车默认跳过)\n'
    printf '  已存在配置将受控原位替换，未选项目保持原有状态。\n'
    printf '======================================================\n\n'
    if ! running_kernel_modules_available; then
        printf '  ◊ 提示：内核已升级，zram 与新内核模块将于 reboot 后激活；\n'
        printf '          1–2 GiB 机器若此刻选装 paru 将自动限制为预编译版本 (paru-bin)。\n\n'
    fi

    print_optional_items
    printf '\n------------------------------------------------------\n'
    printf '  提示: 输入编号 (1 3 6)、范围 (1-4)、all 全选，直接回车或 q 跳过\n'

    local raw_choice="" parsed_choice="" resolved_choice=""
    while true; do
        if ! read -r -u "$tty_fd" -p "请选择 [1-${#OPTIONAL_REGISTRY[@]} / 1-4 / all / 回车跳过]: " raw_choice; then
            printf '\n✗ 未读取到有效的选配输入，停止执行\n' >&2
            return 1
        fi
        if parsed_choice=$(parse_optional_selection "$raw_choice"); then
            break
        fi
    done

    if [[ -z "$parsed_choice" ]]; then
        PLAN_OPTIONAL_CHOICE=""
        PLAN_OPTIONAL_DESC="跳过"
        printf '  ∅ 已跳过可选扩展与工具链选配。\n'
        return 0
    fi

    resolved_choice=$(resolve_optional_dependencies "$parsed_choice")

    local -a _OPT_LABEL=() _OPT_RC_TAG=() _OPT_ENV_TAG=() _OPT_PRECHECKS=() _OPT_SUDO=() _OPT_HANDLER=()
    local _OPT_REQUIRE_SUDO=0
    load_optional_registry

    local -a initial_items=() selected_items=() auto_bound_labels=() summary_labels=()
    read -ra initial_items <<< "$parsed_choice"
    read -ra selected_items <<< "$resolved_choice"

    local -A explicit_map=()
    local item
    for item in "${initial_items[@]}"; do
        explicit_map["$item"]=1
    done
    for item in "${selected_items[@]}"; do
        if [[ -z "${explicit_map[$item]:-}" ]]; then
            auto_bound_labels+=("${item})${_OPT_LABEL[item]}")
        fi
        summary_labels+=("${item})${_OPT_LABEL[item]}")
    done
    if (( ${#auto_bound_labels[@]} > 0 )); then
        printf '  ↳ 已自动绑定前置依赖项: %s\n' "${auto_bound_labels[*]}"
    fi

    validate_optional_plan "$resolved_choice" || return 1

    PLAN_OPTIONAL_CHOICE="$resolved_choice"
    PLAN_OPTIONAL_DESC="${summary_labels[*]}"
}

collect_host_init_plan() {
    printf '\n↦ [0/8] 收集配置策略并确认摘要...\n'
    local tty_fd="" close_tty=0 rc=0
    open_interactive_tty tty_fd close_tty "未检测到交互终端，请在交互式终端（如 SSH）中执行" || return 1

    collect_hostname_plan "$tty_fd" || rc=$?
    if (( rc == 0 )); then
        collect_mirror_plan "$tty_fd" || rc=$?
    fi
    if (( rc == 0 )); then
        collect_swap_plan "$tty_fd" || rc=$?
    fi
    if (( rc == 0 )); then
        collect_optional_plan "$tty_fd" || rc=$?
    fi
    if (( rc != 0 )); then
        close_interactive_tty "$tty_fd" "$close_tty"
        return "$rc"
    fi

    printf '\n================ 初始化配置摘要 ================\n'
    if (( PLAN_HOSTNAME_SET )); then
        printf '  1) 主机名: %s（修改）\n' "$PLAN_HOSTNAME"
    else
        printf '  1) 主机名: %s（保持当前）\n' "$PLAN_HOSTNAME"
    fi
    printf '  2) Pacman 镜像源: %s\n' "$PLAN_MIRROR_DESC"
    [[ -z "$PLAN_MIRROR_WARNINGS" ]] || printf '     ◊ %s\n' "$PLAN_MIRROR_WARNINGS"
    printf '  3) 内存/Swap: %s\n' "$PLAN_SWAP_DESC"
    printf '  4) 可选扩展与工具链: %s\n' "$PLAN_OPTIONAL_DESC"
    printf '================================================\n'

    local confirm=""
    if ! read -r -u "$tty_fd" -p "确认以上配置并开始执行第 1–8 步？[y/N]: " confirm; then
        close_interactive_tty "$tty_fd" "$close_tty"
        printf '\n✗ 未读取到确认输入，已取消初始化\n' >&2
        return 1
    fi
    close_interactive_tty "$tty_fd" "$close_tty"

    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        printf '∅ 已取消初始化，未对系统做任何更改\n' >&2
        return 1
    fi
}

run_package_init() {
    sudo /usr/bin/bash --noprofile --norc -s <<'ROOT'
set -Eeuo pipefail
export PATH=/usr/bin LC_ALL=C

pacman-key --init
pacman-key --populate archlinux
pacman -Sy --needed --noconfirm archlinux-keyring
pacman -Syu --needed --noconfirm sudo which less bash-completion
ROOT
}

invoke_network_swap_module() {
    local swap_mode="${1:-$PLAN_SWAP_MODE}"
    case "$swap_mode" in
        auto|zram|swapfile|none|keep) ;;
        *)
            printf '✗ 未提供有效的 Swap 策略 (%s)，禁止运行期回退交互输入\n' "${swap_mode:-空}" >&2
            return 1
            ;;
    esac
    sudo bash "$HOST_ASSET_ROOT/modules/network-swap.sh" --swap "$swap_mode"
}

_SUDO_KEEPALIVE_PID=""

start_sudo_keepalive() {
    local interval="${1:-50}" parent_pid="$BASHPID"
    stop_sudo_keepalive
    (
        local sleep_pid=""
        trap '[[ -z "$sleep_pid" ]] || kill "$sleep_pid" 2>/dev/null || true; exit 0' TERM INT HUP
        while kill -0 "$parent_pid" 2>/dev/null; do
            sleep "$interval" &
            sleep_pid=$!
            wait "$sleep_pid" || break
            sleep_pid=""
            kill -0 "$parent_pid" 2>/dev/null || break
            sudo -n true 2>/dev/null || break
        done
    ) </dev/null >/dev/null 2>&1 &
    _SUDO_KEEPALIVE_PID=$!
}

stop_sudo_keepalive() {
    if [[ -n "${_SUDO_KEEPALIVE_PID:-}" ]]; then
        kill "$_SUDO_KEEPALIVE_PID" 2>/dev/null || true
        wait "$_SUDO_KEEPALIVE_PID" 2>/dev/null || true
        _SUDO_KEEPALIVE_PID=""
    fi
}

invoke_optional_tools_module() {
    apply_optional_plan "${1:-$PLAN_OPTIONAL_CHOICE}" 1
}

run_host_init() {
    # 0. 前置环境只读校验 + 第 0 步集中交互采集与摘要确认
    validate_user_environment
    collect_host_init_plan

    # 1. 验证权限与 SSH 基线
    printf '\n↦ [1/8] 验证用户权限与 SSH 基线...\n'
    local user_name
    user_name="$(id -un)"
    validate_bashrc_block archlinux-base
    [[ ! -L "$HOME/.ssh" ]] || {
        printf '✗ ~/.ssh 不能是符号链接\n' >&2
        return 1
    }
    mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
    [[ -f "$HOME/.ssh/authorized_keys" && ! -L "$HOME/.ssh/authorized_keys" ]] || {
        printf '✗ 未找到常规 ~/.ssh/authorized_keys 文件（或为符号链接）\n' >&2
        return 1
    }
    chmod 600 "$HOME/.ssh/authorized_keys"

    sudo -v || {
        printf '✗ sudo 提权验证失败\n' >&2
        return 1
    }
    start_sudo_keepalive

    # 2. 应用主机名（已在第 0 步确定）
    printf '↦ [2/8] 配置系统主机名...\n'
    local new_host="$PLAN_HOSTNAME"
    if (( PLAN_HOSTNAME_SET )); then
        sudo hostnamectl set-hostname "$new_host"
    else
        printf '  ∅ 保持当前主机名: %s\n' "$new_host"
    fi

    # 3. 镜像源配置、官方密钥环与基础包更新
    printf '↦ [3/8] 配置镜像源、初始化官方密钥环并更新基础系统包...\n'
    apply_mirror_plan "$HOST_DEFAULT_MANAGED_TAG"
    run_package_init

    # 4. 本地化与时区
    printf '↦ [4/8] 配置系统 Locale (en_US.UTF-8)、统一时区 (UTC) 与 NTP 时间同步...\n'
    # 直接修改系统主配置：取消 /etc/locale.gen 中 en_US.UTF-8 的注释并重置 /etc/locale.conf
    sudo sed -i 's/^#[[:space:]]*\(en_US\.UTF-8[[:space:]]\+UTF-8\)/\1/' /etc/locale.gen
    grep -qE '^[[:space:]]*en_US\.UTF-8[[:space:]]+UTF-8([[:space:]]|$)' /etc/locale.gen || echo 'en_US.UTF-8 UTF-8' | sudo tee -a /etc/locale.gen >/dev/null
    sudo locale-gen
    sudo localectl set-locale LANG=en_US.UTF-8
    sudo timedatectl set-timezone UTC
    sudo timedatectl set-ntp true

    # 5. ~/.bashrc 通用受控配置
    printf '↦ [5/8] 写入 ~/.bashrc 通用受控基础配置...\n'

    local default_skeleton base_input="$BASHRC"
    default_skeleton=$'#\n# ~/.bashrc\n#\n\n# If not running interactively, don\'t do anything\n[[ $- != *i* ]] && return\n\nalias ls=\'ls --color=auto\'\nalias grep=\'grep --color=auto\'\nPS1=\'[\u@\h \W]\$ \''
    if [[ -f "$BASHRC" ]] && [[ "$(< "$BASHRC")" == "$default_skeleton" ]]; then
        base_input=/dev/null
    fi

    local base_content
    base_content=$(cat <<'EOF'
# 非交互式 Shell 跳过
[[ $- != *i* ]] && return

# 历史记录
HISTCONTROL=ignoreboth
HISTSIZE=100000
HISTFILESIZE=200000
HISTTIMEFORMAT="%F %T %z "
HISTIGNORE='ls:cd:exit:clear:history:ll'
shopt -s histappend
shopt -s checkwinsize

# 常用别名
alias ll='ls -alF'

# 彩色输出与快捷键
test -r ~/.dircolors && eval "$(dircolors -b ~/.dircolors)" || eval "$(dircolors -b)"
alias ls='ls --color=auto'
alias grep='grep --color=auto'

bind '"\e[A": history-search-backward'
bind '"\e[B": history-search-forward'

# 自动补全
if ! shopt -oq posix && [[ -f /usr/share/bash-completion/bash_completion ]]; then
    . /usr/share/bash-completion/bash_completion
fi

# 终端提示符 (精简双色: 绿主机 + 蓝路径)
if [[ -t 1 ]] && command -v tput >/dev/null 2>&1 && [[ "$(tput colors 2>/dev/null || echo 0)" -ge 8 ]]; then
    PS1='\[\e[01;32m\]\u@\h\[\e[00m\]:\[\e[01;34m\]\w\[\e[00m\]\$ '
else
    PS1='[\u@\h \W]\$ '
fi

# 环境变量
export LESS='-R -F'
export PAGER=less
export MANPAGER='less -R'

# 用户驻留 (Linger) 运行时目录防御式补齐
if [[ -z "${XDG_RUNTIME_DIR:-}" && -d "/run/user/$(id -u)" ]]; then
    export XDG_RUNTIME_DIR="/run/user/$(id -u)"
fi
EOF
    )

    apply_bashrc_block "archlinux-base" "$base_content" "$base_input"
    normalize_history

    # 6–7. 内核网络调优、资源上限与 Swap 策略（委派给纯非交互 network-swap 模块）
    printf '↦ [6/8] 配置内核网络参数、系统资源上限与 Swap (%s)...\n' "$PLAN_SWAP_DESC"
    invoke_network_swap_module "$PLAN_SWAP_MODE"

    # 8. 可选扩展与工具链选配（同进程调用 optional-tools 模块）
    printf '↦ [8/8] 可选扩展与工具链选配...\n'
    invoke_optional_tools_module "$PLAN_OPTIONAL_CHOICE"
    stop_sudo_keepalive

    printf '\n✓ 系统初始化与选配阶段完成。\n'
    printf '   用户: %s | 主机名: %s | 时区: UTC (NTP 同步) | 语言: en_US.UTF-8 | Swap: %s\n' \
        "$user_name" "$new_host" "$PLAN_SWAP_DESC"
    if ! running_kernel_modules_available; then
        printf '   ◊ 检测到内核已升级（当前运行内核模块目录已移除），请先执行 sudo reboot 重启后再初始化防火墙或验证 BBR/zram（重启后所有 Shell 与环境配置将一并生效）。\n'
    fi
}

main() {
    if (( $# > 1 )) || { (( $# == 1 )) && [[ "$1" != "--help" ]]; }; then
        printf '✗ 不支持的参数: %s\n' "$*" >&2
        printf '用法: %s [--help]\n' "$0" >&2
        return 2
    fi
    case "${1:-}" in
        "")
            ensure_host_assets
            validate_arch_host
            require_interactive_tty
            _HOST_INIT_COMPLETED=0
            _main_on_exit() {
                local _exit_rc=$?
                stop_sudo_keepalive || true
                host_cleanup_paths || true
                if (( _exit_rc != 0 && ! ${_HOST_INIT_COMPLETED:-0} && ! ${OPTIONAL_FAILURE_HINT_SHOWN:-0} )); then
                    if running_kernel_modules_available; then
                        print_reload_hint partial || true
                    else
                        print_reboot_reload_hint partial || true
                    fi
                fi
                return "$_exit_rc"
            }
            trap '_main_on_exit' EXIT
            trap 'exit 130' INT
            trap 'exit 143' TERM
            run_host_init
            _HOST_INIT_COMPLETED=1
            trap host_cleanup_paths EXIT
            if running_kernel_modules_available; then
                print_reload_hint final
            fi
            ;;
        --help)
            printf '用法: %s [--help]\n' "$0"
            printf '执行 Arch Linux 基础环境初始化与可选工具链选配。\n'
            ;;
    esac
}

main "$@"
