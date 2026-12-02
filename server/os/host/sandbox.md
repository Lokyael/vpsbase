# 可丢弃开发/测试/沙盒实机装配

将已完成 [vps2arch](../reinstall/vps2arch.md) 重装（或已具备 `wheel` 公钥运维用户）的 Arch Linux x86-64 主机装配为可丢弃开发/测试/沙盒实机：第 `0` 步前置确认全部选项后无人值守执行，直接复用已有用户与公钥并接管 `/etc/nftables.conf`。**仅适用于可丢弃测试/沙盒机**；生产宿主请使用 [系统配置](archlinux.md) 与 [nftables](nftables.md)。

**前置条件**：
- 确认云厂商后台 **网页 VNC 控制台**（及系统快照/重装）可用，防止源 IP 收敛或网络变更失联；
- 目标机已存在具备 `~/.ssh/authorized_keys` 的 `wheel` 运维用户（[vps2arch](../reinstall/vps2arch.md) 重装后默认已就绪）；
- 若目标机已有自定义 `/etc/nftables.conf`，请先核对后再执行（`/etc/nftables.d/*.conf` 业务片段会保留引用）。

## 1. 交互式装配目标主机

通过当前 `wheel` 运维用户 SSH 登录目标机直接执行（无需修改命令行参数；第 `0` 步自动探测当前运维用户、已有 Swap 与当前 SSH 客户端 IPv4，其余按交互提示选择或回车保持）：

```bash
script=$(mktemp "${TMPDIR:-/tmp}/sandbox-init.XXXXXX")
trap 'rm -f -- "$script"' EXIT
curl -fL --progress-bar https://raw.githubusercontent.com/Lokyael/vpsbase/main/server/os/host/sandbox-init.sh -o "$script" &&
  [[ -s "$script" ]] &&
  sudo bash "$script"
```

- **第 `0` 步配置项**：复用 `wheel` 用户（默认 `$SUDO_USER`）、是否授予 `NOPASSWD: ALL` sudo（默认 `Y`）、Pacman 镜像源（回车保持现有）、Swap 策略（已有自动跳过）、追加官方包（回车跳过）、是否安装 `herdr-core (hc)` 持久化终端（默认 `N`）与 SSH 源 IPv4 白名单（默认纳入当前 SSH 客户端 IP）。
- **内核升级断点**：若 `pacman -Syu` 升级了内核导致当前运行内核模块目录缺失，脚本会先完成软件包、配置落盘及可选组件后阻断于防火墙加载阶段；执行 `sudo reboot` 后再次运行同一命令即可幂等续完。

## 2. 控制端接入与常用操作

装配完成后，直接沿用控制端 `~/.ssh/config` 连接即可（建议开启 `ControlMaster` 连接复用）：

```bash
ssh [HERE_SSH_HOST] '[HERE_COMMAND]'
```

若启用了 `herdr-core`，接入持久化交互终端（`hc` 原生通过 SSH 桥接本地 Unix Socket，不暴露额外公网端口）：

```bash
hc machine add [HERE_SSH_HOST]
hc run --on [HERE_SSH_HOST] --bg --name shell '[HERE_COMMAND]'
```

## 3. 白名单与快照维护

- 运行完第 1 步并核验新终端 SSH 登录正常后，建议立即在云厂商控制台为系统盘打一个干净基准快照；
- 临时追加允许访问 SSH 的管理 IPv4（重载或重启后失效）；永久修改白名单请重跑装配脚本：

```bash
sudo nft add element inet filter ssh_allow_v4 { [HERE_TEMP_IPV4] }
```
