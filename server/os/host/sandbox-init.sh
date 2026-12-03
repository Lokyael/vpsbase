#!/usr/bin/env bash
#
# server/os/host/sandbox-init.sh
# Arch Linux x86-64 可丢弃开发/测试/沙盒主机前置交互式装配入口（复用既有 wheel 运维用户）
#

set -Eeuo pipefail

readonly SCRIPT_NAME="sandbox-init.sh"
readonly SANDBOX_MANAGED_TAG="# managed-by: sandbox-init"
readonly DEFAULT_ROLLBACK_SEC=90

HOST_SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
if [[ -z "${HOST_ASSET_ROOT:-}" && -f "$HOST_SCRIPT_DIR/_hostlib.sh" ]]; then
    HOST_ASSET_ROOT="$HOST_SCRIPT_DIR"
fi

ensure_sandbox_assets() {
    if [[ -n "${HOST_ASSET_ROOT:-}" && -f "$HOST_ASSET_ROOT/_hostlib.sh" ]] && declare -F atomic_write_file >/dev/null 2>&1; then
        (( ! WITH_HERDR )) || host_ensure_modules "modules/herdr-core.sh"
        (( ! WITH_GITHUB520 )) || host_ensure_modules "modules/github-hosts.sh"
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
    local -a needed=("modules/network-swap.sh")
    (( ! WITH_HERDR )) || needed+=("modules/herdr-core.sh")
    (( ! WITH_GITHUB520 )) || needed+=("modules/github-hosts.sh")
    host_ensure_modules "${needed[@]}"
    # shellcheck source=server/os/host/modules/network-swap.sh
    source "$HOST_ASSET_ROOT/modules/network-swap.sh"
}

TARGET_USER=""
GRANT_NOPASSWD=1
WITH_HERDR="${WITH_HERDR:-0}"
WITH_GITHUB520="${WITH_GITHUB520:-0}"
PLAN_GITHUB520_DESC="${PLAN_GITHUB520_DESC:-跳过}"
GITHUB_HOSTS_FILE="${GITHUB_HOSTS_FILE:-/etc/hosts}"
GITHUB_PROBE_MAX_MS="${GITHUB_PROBE_MAX_MS:-800}"
declare -a EXTRA_PKGS=()
declare -a RESOLVED_ALLOW_V4=()

if [[ -n "${HOST_ASSET_ROOT:-}" && -f "$HOST_ASSET_ROOT/_hostlib.sh" ]]; then
    ensure_sandbox_assets
fi

usage() {
    cat <<'EOF'
用法: sudo bash server/os/host/sandbox-init.sh [--help]

将一台已完成 vps2arch 重装（或已具备 wheel 公钥用户）的 Arch Linux x86-64 主机装配为可丢弃测试/沙盒实机：
  - 第 0 步前置交互采集并确认：复用既有 wheel 运维用户、免密 sudo、镜像源、Swap、附加包、GitHub520 Hosts、herdr-core 与 SSH 源 IPv4 白名单
  - 确认后全程无交互执行软件包安装、BBR/FQ 与 Swap、sudoers、按需 GitHub520/herdr-core 与 nftables 源 IPv4 白名单（含 90 秒回滚保护）
EOF
}

validate_ipv4_cidr() {
    local raw="$1" ip prefix o
    local -a octets=()
    if [[ "$raw" == */* ]]; then
        ip="${raw%/*}"
        prefix="${raw#*/}"
        [[ "$prefix" =~ ^[0-9]{1,2}$ ]] && (( prefix >= 0 && prefix <= 32 )) || return 1
    else
        ip="$raw"
        prefix=32
    fi
    [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    IFS='.' read -r -a octets <<< "$ip"
    (( ${#octets[@]} == 4 )) || return 1
    for o in "${octets[@]}"; do
        [[ "$o" =~ ^(0|[1-9][0-9]{0,2})$ ]] && (( o >= 0 && o <= 255 )) || return 1
    done
    if (( prefix == 32 )); then
        printf '%s\n' "$ip"
    else
        printf '%s/%s\n' "$ip" "$prefix"
    fi
}

extract_ssh_client_ipv4() {
    local conn="${SSH_CONNECTION:-${SSH_CLIENT:-}}"
    local client_ip
    [[ -n "$conn" ]] || return 1
    client_ip="${conn%% *}"
    if [[ "$client_ip" == ::ffff:* ]]; then
        client_ip="${client_ip#::ffff:}"
    fi
    validate_ipv4_cidr "$client_ip"
}

validate_existing_wheel_user() {
    local user="$1" home_dir ssh_dir auth_file line valid_count=0
    [[ "$user" =~ ^[a-z_][a-z0-9_-]{0,31}$ && "$user" != "root" ]] || {
        printf '  ◊ 无效的非 root 用户名: %s\n' "$user" >&2
        return 1
    }
    id "$user" >/dev/null 2>&1 || {
        printf '  ◊ 用户不存在: %s\n' "$user" >&2
        return 1
    }
    id -nG "$user" | tr ' ' '\n' | grep -Fxq wheel || {
        printf '  ◊ 用户 %s 不在 wheel 组\n' "$user" >&2
        return 1
    }
    home_dir=$(getent passwd "$user" | cut -d: -f6)
    [[ -n "$home_dir" && -d "$home_dir" ]] || {
        printf '  ◊ 无法定位用户家目录: %s\n' "$user" >&2
        return 1
    }
    ssh_dir="$home_dir/.ssh"
    auth_file="$ssh_dir/authorized_keys"
    [[ ! -L "$ssh_dir" && ! -L "$auth_file" ]] || {
        printf '  ◊ 用户 %s 的 .ssh 或 authorized_keys 不得为符号链接\n' "$user" >&2
        return 1
    }
    [[ -f "$auth_file" && -s "$auth_file" ]] || {
        printf '  ◊ 用户 %s 缺少非空常规 authorized_keys: %s\n' "$user" "$auth_file" >&2
        return 1
    }
    if command -v ssh-keygen >/dev/null 2>&1; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            line=$(trim_ws "$line")
            [[ -n "$line" && "$line" != \#* ]] || continue
            if ssh-keygen -lf - <<< "$line" >/dev/null 2>&1; then
                valid_count=$(( valid_count + 1 ))
            fi
        done < "$auth_file"
        (( valid_count > 0 )) || {
            printf '  ◊ %s 中未找到有效 SSH 公钥\n' "$auth_file" >&2
            return 1
        }
    fi
}

detect_default_wheel_user() {
    local sudo_u="${SUDO_USER:-}"
    if [[ -n "$sudo_u" && "$sudo_u" != "root" ]] && validate_existing_wheel_user "$sudo_u" >/dev/null 2>&1; then
        printf '%s\n' "$sudo_u"
        return 0
    fi
    local name uid
    while IFS=: read -r name _ uid _ _ _ _; do
        [[ -n "$name" && "$uid" =~ ^[0-9]+$ ]] || continue
        (( uid >= 1000 && uid < 65534 )) || continue
        if validate_existing_wheel_user "$name" >/dev/null 2>&1; then
            printf '%s\n' "$name"
            return 0
        fi
    done < <(getent passwd 2>/dev/null || true)
    return 1
}

collect_target_user_plan() {
    local tty_fd="$1" default_user="" input_user="" chosen="" prompt=""
    default_user=$(detect_default_wheel_user || true)
    if [[ -n "$default_user" ]]; then
        prompt="目标 wheel 运维用户（复用已有公钥）[默认: ${default_user}，回车保持]: "
    else
        prompt="目标 wheel 运维用户（须已存在且具备 authorized_keys）: "
    fi
    while true; do
        if ! read -r -u "$tty_fd" -p "$prompt" input_user; then
            printf '\n✗ 未读取到目标运维用户输入，停止装配\n' >&2
            return 1
        fi
        input_user=$(trim_ws "$input_user")
        chosen="${input_user:-$default_user}"
        if [[ -z "$chosen" ]]; then
            printf '  ◊ 未找到可用的 wheel 组运维用户及 ~/.ssh/authorized_keys；请先通过 vps2arch 重装或创建具备公钥的 wheel 用户\n' >&2
            [[ -n "$default_user" ]] && continue || return 1
        fi
        if validate_existing_wheel_user "$chosen"; then
            TARGET_USER="$chosen"
            return 0
        fi
        [[ -n "$default_user" ]] || return 1
    done
}

prompt_yes_no() {
    local tty_fd="$1" prompt="$2" default_ans="$3" err_label="$4" out_var="$5" ans=""
    local -n _yn_ref="$out_var"
    while true; do
        if ! read -r -u "$tty_fd" -p "$prompt" ans; then
            printf '\n✗ 未读取到%s选择，停止装配\n' "$err_label" >&2
            return 1
        fi
        ans=$(trim_ws "$ans")
        case "${ans:-$default_ans}" in
            y|Y) _yn_ref=1; return 0 ;;
            n|N) _yn_ref=0; return 0 ;;
            *) printf '  ◊ 输入无效 (%s)，请输入 y 或 n\n' "$ans" >&2 ;;
        esac
    done
}

collect_pkgs_plan() {
    local tty_fd="$1" raw="" token bad=0
    local -a tokens=() parsed=()
    while true; do
        if ! read -r -u "$tty_fd" -p "追加安装的官方 pacman 软件包（空格或逗号分隔，直接回车跳过）: " raw; then
            printf '\n✗ 未读取到软件包输入，停止装配\n' >&2
            return 1
        fi
        raw="${raw//,/ }"
        read -ra tokens <<< "$raw" || true
        parsed=()
        bad=0
        for token in ${tokens[@]+"${tokens[@]}"}; do
            if [[ ! "$token" =~ ^[a-z0-9@._+-]+$ ]]; then
                printf '  ◊ 无效软件包名称: %s\n' "$token" >&2
                bad=1
                break
            fi
            parsed+=("$token")
        done
        if (( ! bad )); then
            EXTRA_PKGS=(${parsed[@]+"${parsed[@]}"})
            return 0
        fi
    done
}

collect_allowlist_plan() {
    local tty_fd="$1" current_ip="" raw="" item norm bad=0 prompt=""
    local -a tokens=() next_list=()
    local -A seen=()
    current_ip=$(extract_ssh_client_ipv4 2>/dev/null || true)
    if [[ -n "$current_ip" ]]; then
        prompt="SSH 源 IPv4 白名单（已自动纳入当前客户端 ${current_ip}；可输入追加 IPv4/CIDR，空格或逗号分隔，回车仅用当前 IP）: "
    else
        prompt="SSH 源 IPv4 白名单（未检测到 SSH 来源 IP，请至少输入一个 IPv4/CIDR，空格或逗号分隔）: "
    fi

    while true; do
        if ! read -r -u "$tty_fd" -p "$prompt" raw; then
            printf '\n✗ 未读取到白名单输入，停止装配\n' >&2
            return 1
        fi

        next_list=()
        seen=()
        bad=0
        if [[ -n "$current_ip" ]]; then
            seen["$current_ip"]=1
            next_list+=("$current_ip")
        fi

        raw="${raw//,/ }"
        read -ra tokens <<< "$raw" || true
        for item in ${tokens[@]+"${tokens[@]}"}; do
            if ! norm=$(validate_ipv4_cidr "$item"); then
                printf '  ◊ 无效允许源 IPv4/CIDR: %s\n' "$item" >&2
                bad=1
                break
            fi
            if [[ -z "${seen[$norm]:-}" ]]; then
                seen["$norm"]=1
                next_list+=("$norm")
            fi
        done

        if (( bad )); then
            continue
        fi
        if (( ${#next_list[@]} == 0 )); then
            printf '  ◊ 源 IPv4 白名单不能为空，请至少输入一个有效 IPv4/CIDR\n' >&2
            continue
        fi
        RESOLVED_ALLOW_V4=("${next_list[@]}")
        return 0
    done
}

is_github520_managed() {
    if command -v systemctl >/dev/null 2>&1 && systemctl is-enabled --quiet sandbox-github-hosts.timer 2>/dev/null; then
        return 0
    fi
    [[ -f "$GITHUB_HOSTS_FILE" ]] && grep -Fqx '# managed-by: github-hosts start' "$GITHUB_HOSTS_FILE"
}

probe_github_direct_reachability() {
    local tmp_dir pid1="" pid2="" res1="FAIL" res2="FAIL"
    local -a labels=("github.com" "raw") urls=("https://github.com" "https://raw.githubusercontent.com")
    tmp_dir=$(mktemp -d) || {
        printf '无法创建探测临时目录'
        return 1
    }

    local idx
    for idx in 0 1; do
        (
            local out="" code="" ttfb="" ms=""
            if out=$(LC_ALL=C curl -sS -o /dev/null --connect-timeout 2 --max-time 3 \
                -w '%{http_code} %{time_starttransfer}' "${urls[$idx]}" 2>/dev/null); then
                read -r code ttfb _ <<< "$out"
                if [[ "$code" =~ ^[234][0-9]{2}$ && -n "$ttfb" ]]; then
                    ms=$(LC_ALL=C awk -v t="$ttfb" 'BEGIN { m = int(t * 1000 + 0.5); if (m < 1) m = 1; print m }')
                    if (( ms <= GITHUB_PROBE_MAX_MS )); then
                        printf 'OK:%sms\n' "$ms" > "$tmp_dir/$idx"
                    else
                        printf 'SLOW:%sms\n' "$ms" > "$tmp_dir/$idx"
                    fi
                else
                    printf 'FAIL:HTTP %s\n' "${code:-000}" > "$tmp_dir/$idx"
                fi
            else
                printf 'FAIL:不可达/超时\n' > "$tmp_dir/$idx"
            fi
        ) &
        if (( idx == 0 )); then pid1=$!; else pid2=$!; fi
    done
    wait "$pid1" || true
    wait "$pid2" || true

    [[ -f "$tmp_dir/0" ]] && res1=$(cat "$tmp_dir/0")
    [[ -f "$tmp_dir/1" ]] && res2=$(cat "$tmp_dir/1")
    rm -rf -- "$tmp_dir" 2>/dev/null || true

    printf '%s=%s, %s=%s' "${labels[0]}" "${res1#*:}" "${labels[1]}" "${res2#*:}"
    [[ "$res1" == OK:* && "$res2" == OK:* ]]
}

collect_github520_plan() {
    local tty_fd="$1" default_ans="n" prompt="" probe_detail=""
    if is_github520_managed; then
        printf '  ∘ 检测到本机已配置 GitHub520 Hosts 自动更新\n'
        prompt="是否保留并更新 GitHub520 Hosts 自动更新（每 6 小时同步）？[Y/n]: "
        default_ans="y"
    elif probe_detail=$(probe_github_direct_reachability); then
        printf '  ∘ GitHub 直连探测正常 (%s)\n' "$probe_detail"
        prompt="是否配置 GitHub520 Hosts 自动更新（默认跳过）？[y/N]: "
        default_ans="n"
    else
        printf '  ∘ GitHub 直连探测异常或高延迟 (%s)\n' "$probe_detail"
        prompt="是否配置 GitHub520 Hosts 自动更新（建议启用，每 6 小时同步）？[Y/n]: "
        default_ans="y"
    fi

    prompt_yes_no "$tty_fd" "$prompt" "$default_ans" " GitHub520 Hosts " WITH_GITHUB520 || return $?
    if (( WITH_GITHUB520 )); then
        if [[ "$default_ans" == "y" ]] && is_github520_managed; then
            PLAN_GITHUB520_DESC="保留并更新（每 6 小时自动同步）"
        else
            PLAN_GITHUB520_DESC="启用并配置每 6 小时自动更新"
        fi
    else
        PLAN_GITHUB520_DESC="跳过"
    fi
}

collect_sandbox_plan() {
    printf '\n↦ [0] 收集沙盒装配策略并确认摘要...\n'
    local tty_fd="" close_tty=0 rc=0
    open_interactive_tty tty_fd close_tty "未检测到交互终端，请在交互式终端（如 SSH）中执行" || return 1

    collect_target_user_plan "$tty_fd" || rc=$?
    (( rc != 0 )) || prompt_yes_no "$tty_fd" "是否授予 ${TARGET_USER} 免密 sudo (NOPASSWD: ALL)？[Y/n]: " y "免密 sudo " GRANT_NOPASSWD || rc=$?
    (( rc != 0 )) || collect_mirror_plan "$tty_fd" || rc=$?
    (( rc != 0 )) || collect_swap_plan "$tty_fd" || rc=$?
    (( rc != 0 )) || collect_pkgs_plan "$tty_fd" || rc=$?
    (( rc != 0 )) || collect_github520_plan "$tty_fd" || rc=$?
    (( rc != 0 )) || prompt_yes_no "$tty_fd" "是否安装 herdr-core (hc) 持久化终端并配置 systemd --user 常驻？[y/N]: " n " herdr-core " WITH_HERDR || rc=$?
    (( rc != 0 )) || collect_allowlist_plan "$tty_fd" || rc=$?
    if (( rc != 0 )); then
        close_interactive_tty "$tty_fd" "$close_tty"
        return "$rc"
    fi

    printf '\n================ 沙盒装配摘要 ================\n'
    printf '  1) 复用运维用户: %s（NOPASSWD sudo: %s）\n' "$TARGET_USER" "$( (( GRANT_NOPASSWD )) && echo "是" || echo "否（沿用 wheel 密码验证）" )"
    printf '  2) Pacman 镜像源: %s\n' "$PLAN_MIRROR_DESC"
    [[ -z "$PLAN_MIRROR_WARNINGS" ]] || printf '     ◊ %s\n' "$PLAN_MIRROR_WARNINGS"
    printf '  3) 内存/Swap: %s\n' "$PLAN_SWAP_DESC"
    printf '  4) 追加软件包: %s\n' "$( (( ${#EXTRA_PKGS[@]} )) && printf '%s' "${EXTRA_PKGS[*]}" || echo "无" )"
    printf '  5) GitHub520 Hosts: %s\n' "$PLAN_GITHUB520_DESC"
    printf '  6) herdr-core (hc): %s\n' "$( (( WITH_HERDR )) && echo "安装并配置 systemd --user 常驻" || echo "跳过" )"
    printf '  7) SSH 源 IPv4 白名单: %s\n' "${RESOLVED_ALLOW_V4[*]}"
    printf '==============================================\n'

    local confirm=""
    if ! read -r -u "$tty_fd" -p "确认以上配置并开始装配？[y/N]: " confirm; then
        close_interactive_tty "$tty_fd" "$close_tty"
        printf '\n✗ 未读取到确认输入，已取消装配\n' >&2
        return 1
    fi
    close_interactive_tty "$tty_fd" "$close_tty"

    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        printf '∅ 已取消装配，未对系统做任何更改\n' >&2
        return 1
    fi
}

detect_ssh_port() {
    local sshd_ports listen_ports port_desc
    sshd_ports=$(sshd -T 2>/dev/null | awk '($1 == "Port" || $1 == "port") && NF == 2 && $2 ~ /^[1-9][0-9]{0,4}$/ && $2 <= 65535 { print $2 }' | sort -u) || fail "无法读取 sshd -T 端口配置"
    port_desc="${sshd_ports:-无}"
    [[ -n "$sshd_ports" && "$sshd_ports" != *$'\n'* ]] || fail "sshd 配置存在多个或零个端口（检测到: ${port_desc//$'\n'/, }），请先核对 sshd 配置"

    listen_ports=$(ss -4 -H -ltnp 2>/dev/null | awk '
        /sshd/ {
            split($4, a, ":");
            p = a[length(a)];
            if (p ~ /^[0-9]+$/) print p;
        }' | sort -u)
    if [[ -z "$listen_ports" ]]; then
        if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet sshd.service 2>/dev/null; then
            fail "sshd.service 处于活动状态但未检测到 IPv4 监听端口"
        fi
    elif ! grep -Fqx -- "$sshd_ports" <<< "$listen_ports"; then
        fail "sshd -T 端口 ($sshd_ports) 与实际监听 ($listen_ports) 不一致"
    fi
    [[ "$sshd_ports" != "443" ]] || fail "SSH 正在使用 443/tcp，拒绝接管"
    printf '%s\n' "$sshd_ports"
}

stage_mirror_and_packages() {
    printf '↦ [1] 配置镜像源并安装通用基础软件包...\n'
    apply_mirror_plan "$SANDBOX_MANAGED_TAG"

    if [[ ! -d /etc/pacman.d/gnupg ]]; then
        pacman-key --init
        pacman-key --populate archlinux
    fi
    pacman -Sy --needed --noconfirm archlinux-keyring

    local -a base_pkgs=(
        sudo openssh git rsync curl jq tar gawk util-linux coreutils findutils sed grep nftables
    )
    (( ${#EXTRA_PKGS[@]} == 0 )) || base_pkgs+=("${EXTRA_PKGS[@]}")
    pacman -Syu --needed --noconfirm "${base_pkgs[@]}"

    (( BASH_VERSINFO[0] >= 5 )) || fail "需要 GNU Bash >= 5，当前: $BASH_VERSION"
    printf '✓ 基础软件包就绪 (Bash %s)\n' "$BASH_VERSION"
}

validate_sudoers_tmp() {
    visudo -cf "$1" >/dev/null
}

stage_sudoers() {
    if (( ! GRANT_NOPASSWD )); then
        printf '∅ [3] 保持现有 wheel sudo 策略，跳过免密 sudo 写入\n'
        return 0
    fi
    printf '↦ [3] 配置 %s 免密 sudo drop-in...\n' "$TARGET_USER"
    # sudoers 按字典序加载且后匹配覆盖先匹配，须排在 vps2arch 写入的 10-wheel 之后
    atomic_write_file /etc/sudoers.d/99-sandbox-sudo 0440 root:root managed "$(cat <<EOF
$SANDBOX_MANAGED_TAG
$TARGET_USER ALL=(ALL:ALL) NOPASSWD: ALL
EOF
)" validate_sudoers_tmp "$SANDBOX_MANAGED_TAG"
    printf '✓ 免密 sudo 已就绪 (/etc/sudoers.d/99-sandbox-sudo)\n'
}

render_sandbox_nftables_conf() {
    local ssh_port="$1"
    shift
    local -a allow_list=("$@")
    local elems="" item
    for item in "${allow_list[@]}"; do
        elems+="${elems:+, }$item"
    done

    cat <<EOF
#!/usr/bin/nft -f
$SANDBOX_MANAGED_TAG

destroy table inet filter

table inet filter {
    set ssh_allow_v4 {
        type ipv4_addr
        flags interval
        elements = { $elems }
    }

    set ssh_ratelimit {
        type ipv4_addr
        size 65536
        flags dynamic,timeout
        timeout 5m
    }

    chain services {
    }

    chain input {
        type filter hook input priority filter; policy drop;

        iif "lo" accept
        ct state invalid drop
        ct state established,related accept

        icmp type echo-request limit rate 5/second burst 5 packets accept

        tcp flags & (fin | syn | rst | ack) != syn ct state new drop
        ip saddr @ssh_allow_v4 tcp dport $ssh_port ct state new update @ssh_ratelimit { ip saddr limit rate over 12/minute burst 10 packets } drop
        ip saddr @ssh_allow_v4 tcp dport $ssh_port accept

        jump services

        limit rate 2/second burst 5 packets log prefix "nftables_DROP: "
        drop
    }

    chain forward {
        type filter hook forward priority filter; policy drop;
    }

    chain output {
        type filter hook output priority filter; policy accept;
    }
}

include "/etc/nftables.d/*.conf"
EOF
}

validate_nft_tmp() {
    nft -c -f "$1" >/dev/null
}

disarm_rollback_timer() {
    local rollback_unit="${1:-}"
    [[ -n "$rollback_unit" ]] || return 0
    systemctl stop "${rollback_unit}.timer" >/dev/null 2>&1 || true
    systemctl reset-failed "${rollback_unit}.timer" "${rollback_unit}.service" >/dev/null 2>&1 || true
}

stage_nftables_allowlist() {
    local ssh_port="$1"
    printf '↦ 配置 nftables SSH 源 IPv4 白名单 (%s)...\n' "${RESOLVED_ALLOW_V4[*]}"

    running_kernel_modules_available \
        || fail "当前运行内核 ($(uname -r)) 模块目录缺失（升级内核后尚未重启），请先 sudo reboot 后重跑本脚本继续加载防火墙。"

    install -d -m 0755 -o root -g root /etc/nftables.d

    local conf_content rollback_unit="" prev_rules=""
    conf_content=$(render_sandbox_nftables_conf "$ssh_port" "${RESOLVED_ALLOW_V4[@]}")

    # 先通过 nft -c 校验并落盘 /etc/nftables.conf，再在内核切换前挂载自动回滚定时器
    atomic_write_file /etc/nftables.conf 0644 root:root takeover "$conf_content" validate_nft_tmp

    if command -v systemd-run >/dev/null 2>&1; then
        prev_rules=$(mktemp /run/.nft-prev.XXXXXX)
        _HOST_CLEANUP_PATHS+=("$prev_rules")
        {
            printf 'flush ruleset\n'
            nft list ruleset 2>/dev/null || true
        } > "$prev_rules"
        rollback_unit="sandbox-fw-rollback-$$"
        systemd-run --unit="$rollback_unit" --on-active="${DEFAULT_ROLLBACK_SEC}s" \
            /usr/bin/nft -f "$prev_rules" >/dev/null 2>&1 || rollback_unit=""
    fi

    if ! nft -f /etc/nftables.conf; then
        disarm_rollback_timer "$rollback_unit"
        if [[ -n "$prev_rules" && -f "$prev_rules" ]]; then
            nft -f "$prev_rules" >/dev/null 2>&1 || true
        fi
        fail "加载 /etc/nftables.conf 失败"
    fi

    disarm_rollback_timer "$rollback_unit"
    [[ -z "$prev_rules" ]] || rm -f -- "$prev_rules"

    systemctl enable nftables.service >/dev/null
    printf '✓ nftables 白名单已生效（SSH 端口 %s/tcp 仅对白名单 IPv4 放行）\n' "$ssh_port"
}

stage_verify_and_summary() {
    local ssh_port="$1"
    printf '↦ 校验目标运维用户环境 (%s)...\n' "$TARGET_USER"

    host_run_as_user "$TARGET_USER" env CHECK_NOPASSWD="$GRANT_NOPASSWD" bash -euo pipefail -c '
        (( EUID != 0 ))
        if (( CHECK_NOPASSWD )); then
            sudo -n true
        fi
        for cmd in awk jq tar git ssh ssh-keygen sed grep curl rsync; do
            command -v "$cmd" >/dev/null 2>&1 || { printf "✗ 缺少命令: %s\n" "$cmd" >&2; exit 1; }
        done
    '

    cat <<EOF

✓ 沙盒装配完成（复用用户: $TARGET_USER | SSH 端口: $ssh_port/tcp | 白名单: ${RESOLVED_ALLOW_V4[*]}）。
EOF

    if (( WITH_HERDR )); then
        cat <<EOF

herdr-core 持久化终端（使用你现有 ~/.ssh/config 主机别名）:
   hc machine add [HERE_SSH_HOST]
   hc run --on [HERE_SSH_HOST] --bg --name shell '[HERE_COMMAND]'
EOF
    fi
}

main() {
    if (( $# > 1 )) || { (( $# == 1 )) && [[ "$1" != "--help" && "$1" != "-h" ]]; }; then
        printf '✗ 不支持的参数: %s\n' "$*" >&2
        usage >&2
        return 2
    fi
    case "${1:-}" in
        -h|--help)
            usage
            return 0
            ;;
        "")
            ensure_sandbox_assets
            validate_arch_host
            (( EUID == 0 )) || fail "请以 root 或 sudo 运行 $SCRIPT_NAME"
            require_interactive_tty
            trap host_cleanup_paths EXIT
            trap 'exit 130' INT
            trap 'exit 143' TERM

            collect_sandbox_plan
            ensure_sandbox_assets

            local ssh_port
            ssh_port=$(detect_ssh_port)

            stage_mirror_and_packages
            printf '↦ [2] 委派 network-swap 模块配置网络参数与 Swap (%s)...\n' "$PLAN_SWAP_MODE"
            bash "$HOST_ASSET_ROOT/modules/network-swap.sh" --swap "$PLAN_SWAP_MODE"
            stage_sudoers
            if (( WITH_GITHUB520 )); then
                printf '↦ [4] 委派 github-hosts 模块配置 GitHub520 Hosts 自动更新...\n'
                bash "$HOST_ASSET_ROOT/modules/github-hosts.sh"
            fi
            if (( WITH_HERDR )); then
                printf '↦ [5] 委派 herdr-core 模块安装持久化交互终端...\n'
                bash "$HOST_ASSET_ROOT/modules/herdr-core.sh" --user "$TARGET_USER"
            fi
            stage_nftables_allowlist "$ssh_port"
            stage_verify_and_summary "$ssh_port"
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
