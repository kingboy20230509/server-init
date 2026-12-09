# Debian / Ubuntu 服务器初始化

重装 Debian 或 Ubuntu 后，用一条命令更新软件包，安装 Cron、sudo、Firewalld 和 Fail2ban，设置 `Asia/Shanghai` 时区，并为 SSH 配置防火墙和登录失败封禁。脚本需要运行中的 systemd 和可交互的终端。

## 一键安装

重装后登录新系统，通过终端执行与你的权限相符的命令。Git 先获取完整的项目文件，随后本机的 Bash 运行安装入口。首次使用前可先在 GitHub 查看这两个脚本。

### root 用户

```bash
apt-get update && apt-get install -y git ca-certificates && git clone --depth 1 https://github.com/kingboy20230509/server-init.git /opt/server-init && cd /opt/server-init && bash install.sh
```

### 已有 sudo 权限的普通用户

```bash
sudo apt-get update && sudo apt-get install -y git ca-certificates && git clone --depth 1 https://github.com/kingboy20230509/server-init.git "$HOME/server-init" && cd "$HOME/server-init" && sudo bash install.sh
```

从 SSH 会话使用 sudo 时，如果本机的 sudo 策略允许，可以用 `sudo --preserve-env=SSH_CONNECTION bash install.sh` 保留当前会话的端口信息。普通用户需已获 sudo 授权。最小化系统若尚未安装 sudo，请使用 root 命令。

私有仓库需要先为执行 `git clone` 的用户配置 GitHub 读取凭据。可以使用 HTTPS 凭据助手或只读部署密钥。使用部署密钥时，克隆地址为 `git@github.com:kingboy20230509/server-init.git`。请将凭据交给 Git 的认证机制，保持命令和项目文件中只有仓库地址。

### 已经克隆过项目

进入已有项目目录，按所需权限执行 `bash install.sh` 或 `sudo bash install.sh`。如需更新脚本，先在该目录执行 `git pull --ff-only`，再运行安装入口。

```bash
cd /opt/server-init && git pull --ff-only && bash install.sh
```

### Debian 云镜像上的软件包冲突

部分 Debian 云镜像预装的 `cloud-init` 与 Firewalld 存在 [Debian 软件包冲突](https://bugs.debian.org/1025618)。脚本会在更新软件包前检查这项冲突，并保留 `cloud-init`。可用下面的模拟命令查看 APT 的安装和卸载计划。

```bash
apt-get -s install firewalld
```

如果模拟显示需要移除 `cloud-init`，请通过云控制台核实实例的网络、SSH 密钥和云平台初始化依赖，处理冲突后再重跑。此前安装中断并留下的 Firewalld 启动保护会在放行并校验 SSH 永久规则后清理。若实例已启用另一套防火墙，脚本会在启用 Firewalld 前提示先处理现有防火墙。

## 运行时的输入

| 提示 | 如何选择 |
| --- | --- |
| SSH 端口 | 核对当前会话、运行中的监听端口、`ssh.socket` 或 `sshd -T` 的检测结果。直接回车沿用结果，也可输入一个或多个端口，以空格分隔。补充输入会与检测结果合并。未探测到端口时必须输入实际端口。 |
| 多个防火墙区域 | 发现多个已绑定或默认区域且需要添加规则时，核对列出的区域。输入 `YES` 后继续，直接回车则停止。 |
| 删除内置 SSH 服务规则 | 仅在 SSH 不使用 22 且发现标准 `ssh` 服务规则时显示。另开一个终端确认 SSH 可重新连接后，可输入 `REMOVE-SSH` 删除对应的内置服务规则。直接回车保留。 |
| 是否重启 | 输入 `YES` 确认重启。直接回车保留当前运行状态。 |

## 防火墙和 Fail2ban

- 首次启动 Firewalld 前，脚本用 `firewall-offline-cmd` 写入并校验永久 TCP 端口规则。已运行的 Firewalld 使用逐条增量更新，同时维护永久与运行时配置。检测到有潜在冲突的独立防火墙服务、直接规则或拒绝策略时，先从服务器控制台检查现有规则及 SSH 访问路径。
- APT 安装期间通过 systemd 临时启动条件阻止尚未配置的 Firewalld 和 Fail2ban 自动启动。若安装中断，保护条件会保留，修复错误后可重跑脚本完成配置。已经运行的 Firewalld 和 Fail2ban 软件包暂缓升级，以保留运行中的规则，脚本结束时恢复原 APT 锁定状态。
- SSH jail 使用 systemd journal 和 Fail2ban 安装包自带的 `firewallcmd-multiport`。动作通过 Firewalld 的直接接口阻断配置中 SSH 端口的新连接，覆盖 IPv4，并在支持 IPv6 时覆盖 IPv6。程序使用包内动作所支持的最多 15 个端口。
- Fail2ban 写入 `/etc/fail2ban/jail.d/99-server-init-sshd.local`。脚本先在临时目录验证合并后的配置，再加载 `sshd` jail。可通过发行版自带的配置机制维护封禁时长等现有策略。重复执行会复用已有端口规则，并在 SSH 动作或端口变化时重新加载对应 jail。
- 云厂商安全组及网络设备上的访问控制仍需允许相同的 SSH 端口。启用防火墙后可另开 SSH 会话验证端到端连通性，再关闭原有会话。

安装脚本通过本机已有的 APT 软件源获取发行版软件包。端口探测、服务状态、规则和封禁信息只在本机处理和显示。

## 本机查看状态

```bash
sudo systemctl status cron.service firewalld.service fail2ban.service
sudo firewall-cmd --list-all-zones
sudo firewall-cmd --permanent --list-all-zones
sudo fail2ban-client status sshd
```

如果脚本报错，先按提示的步骤和行号检查，必要时通过控制台执行 `journalctl -u firewalld -u fail2ban -n 80` 查看日志，修正后重新运行。

## 项目文件

| 文件 | 用途 |
| --- | --- |
| `server-init.sh` | 环境检查、软件包安装、SSH 探测、防火墙和 Fail2ban 配置、结果与重启确认 |
| `install.sh` | 从克隆目录进入主脚本 |
| `README.md` | 中文安装、使用和排查说明 |
| `.gitignore` | 忽略日志、临时文件和常见本地敏感配置 |
| `LICENSE` | MIT 许可证 |

## 开发检查

以下命令仅检查脚本，可在开发机器执行。

```bash
bash -n install.sh && bash -n server-init.sh
shellcheck install.sh server-init.sh
```
