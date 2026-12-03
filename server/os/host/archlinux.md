# Arch Linux 宿主配置

适用 Arch Linux x86-64 单机，以具备 `sudo` 权限的普通用户经交互式 IPv4 SSH 会话执行（拒绝非交互执行）。按宿主用途**二选一**：

| 路径 | 适用场景 | 核心差异 | 入口 |
| :--- | :--- | :--- | :--- |
| **生产宿主** | 长期运行业务主机（`sbs` / Web 网关） | `archlinux-init.sh` + `nftables-init.sh`；全网 IPv4 SSH 两级限流 + `ssh_dynamic_ban` | [A](#生产宿主) |
| **可丢弃沙盒** | 临时开发、实机验收与可销毁测试机 | `sandbox-init.sh` 装配，可选免密 sudo / `herdr-core`；SSH 仅放行源 IPv4 白名单（覆盖接管 `/etc/nftables.conf`） | [B](#可丢弃沙盒) |

## 生产宿主

**前置条件**：已有 `~/.bashrc` 或 `~/.config/environment.d/50-archlinux-init.conf` 若为符号链接、存在语法错误或受控块标记残缺，先人工修正再执行；若更新升级了内核，先 `sudo reboot` 再初始化防火墙或验收 BBR/zram。

### 1. 系统初始化与工具链选配

在第 `0` 步集中输入主机名、Pacman 镜像源（回车保持当前 `/etc/pacman.d/mirrorlist`，或输入 `y` 对内置预设镜像池实机测速排序）、Swap 策略（`btrfs`/`zfs`/`bcachefs`/`overlay`/`tmpfs` 及未知根文件系统不支持 Swapfile）与第 `8` 步选配（Git、Shell 增强、Micro、paru、Node.js LTS、Go、uv 与 gh，回车跳过全部选配）并确认摘要后，第 `1`–`8` 步全自动无人值守执行（静态环境变量与 `PATH` 写入 `~/.config/environment.d/50-archlinux-init.conf`，`systemd --user` 需重登生效）：

```bash
script=$(mktemp "${TMPDIR:-/tmp}/archlinux-init.XXXXXX")
trap 'rm -f -- "$script"' EXIT
curl -fL --progress-bar https://raw.githubusercontent.com/Lokyael/vpsbase/main/server/os/host/archlinux-init.sh -o "$script" &&
  [[ -s "$script" ]] &&
  bash "$script"
```

重载当前终端配置（若提示已升级内核则先 `sudo reboot`）：

```bash
exec bash -i
```

### 2. 防火墙底座初始化

nftables 防火墙底座的唯一首装入口（仅用于无业务片段的空白宿主；不支持保留 IPv6 邻居发现）。执行前保留当前会话并确认带外控制台可用：

```bash
script=$(mktemp "${TMPDIR:-/tmp}/nftables-init.XXXXXX")
trap 'rm -f -- "$script"' EXIT
curl -fL --progress-bar https://raw.githubusercontent.com/Lokyael/vpsbase/main/server/os/host/nftables-init.sh -o "$script" &&
  [[ -s "$script" ]] &&
  sudo bash "$script"
```

**结果核验**：从新终端验证 IPv4 SSH 登录后再关闭旧会话（DHCPv4 宿主另核验取址与续租）；异常按[防火墙运维与恢复](#4-防火墙运维与恢复)排查。

### 3. 系统与内核参数核验

```bash
sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc net.core.rmem_max
ulimit -n
swapon --show
free -h
```

### 4. 防火墙运维与恢复

`/etc/nftables.conf` 由首装脚本生成，勿直接手改；`ssh_dynamic_ban` 仅存于运行态（365 天不续期），完整重载或重启会清空该集合及限速状态。变更 `/etc/nftables.d/*.conf` 业务片段或排查异常时，保留当前 SSH 会话并确认带外控制台可用后执行：

```bash
# 预检通过后重载配置（变更 /etc/nftables.d/*.conf 后）
sudo nft -c -f /etc/nftables.conf && sudo nft -f /etc/nftables.conf

# 只读排查单元、配置语法、规则与 IPv4 TCP 监听
systemctl is-enabled nftables.service
sudo journalctl -b -u nftables.service --no-pager
sudo nft -c -f /etc/nftables.conf
sudo nft list ruleset
sudo ss -4 -ltnp

# 查看或手动封禁 / 解封 IPv4
sudo nft list set inet filter ssh_dynamic_ban
sudo nft add element inet filter ssh_dynamic_ban { [HERE_IP] }
sudo nft delete element inet filter ssh_dynamic_ban { [HERE_IP] }
```

修正后从**新终端**验证 IPv4 SSH 登录成功，再关闭原会话。

## 可丢弃沙盒

**仅适用于可丢弃测试/沙盒机**，直接复用已有 `wheel` 公钥运维用户（[vps2arch](../reinstall/vps2arch.md) 重装后默认已就绪）并接管 `/etc/nftables.conf`（保留 `/etc/nftables.d/*.conf` 引用）。执行前确认云厂商**网页 VNC 控制台**与快照/重装可用，若有自定义 `/etc/nftables.conf` 先行核对。

### 1. 装配与断点续跑

第 `0` 步自动探测当前 `wheel` 用户、当前主镜像、已有 Swap、GitHub 直连状态与当前 SSH 客户端 IPv4，其余按交互提示确认（免密 sudo、镜像测速优选或保持当前、附加包、GitHub520 Hosts 自动更新、`herdr-core` 与 SSH 源 IPv4 白名单）；若升级内核导致运行内核模块目录缺失，将在防火墙加载前阻断，`sudo reboot` 后重跑同一命令即可续完：

```bash
script=$(mktemp "${TMPDIR:-/tmp}/sandbox-init.XXXXXX")
trap 'rm -f -- "$script"' EXIT
curl -fL --progress-bar https://raw.githubusercontent.com/Lokyael/vpsbase/main/server/os/host/sandbox-init.sh -o "$script" &&
  [[ -s "$script" ]] &&
  sudo bash "$script"
```

### 2. 临时放行管理 IPv4

重载或重启后失效；永久修改请重跑 `sandbox-init.sh`：

```bash
sudo nft add element inet filter ssh_allow_v4 { [HERE_TEMP_IPV4] }
```
