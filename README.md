# vps-init

[![测试](https://github.com/dagenduizhanga/vps-init/actions/workflows/ci.yml/badge.svg)](https://github.com/dagenduizhanga/vps-init/actions/workflows/ci.yml)

新 VPS 到手后，用一个 Bash 菜单设置时区、校时、补齐常用工具，也可以配置 SSH 和防火墙、更新系统。各项独立执行，退出后自动清理下载的源码。

## 快速开始

用 root 登录 Linux VPS，打开菜单。

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/dagenduizhanga/vps-init/main/install.sh)
```

```text
  vps-init v0.7.0
  ──────────────────────────────────────────────
  主机        vps-sg-1 · Debian GNU/Linux 12 (bookworm)
  SSH         密码登录开启中 · root 允许密码 · 0 把公钥
  防火墙      UFW · 未启用
  时间        Etc/UTC · 自动校时 已同步
  建议        新机推荐顺序：1 系统初始化 → 2 SSH 密钥登录 → 3 防火墙
  ──────────────────────────────────────────────
  1  系统初始化      时区(默认 Asia/Singapore)、自动校时、常用工具  [自动]
  2  SSH 密钥登录    安装公钥，关闭所有用户密码登录  [需验证]
  3  防火墙          放行 SSH 后启用，可选业务端口  [需验证]
  4  系统更新        升级全部软件包  [需确认]
  5  详细状态        查看硬件、网络、SSH 与防火墙详情
  0  退出
```

只做基础初始化，选 **1** 即可。默认时区为 `Asia/Singapore`，不会改 SSH、防火墙或升级整个系统。已有服务的机器，建议先做只读预览（`system`、`ssh`、`firewall` 均支持 `--check`，无需 root）：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/dagenduizhanga/vps-init/main/install.sh) system --check
```

没有 curl 时，启动器也支持 GNU Wget。

```bash
bash <(wget -qO- https://raw.githubusercontent.com/dagenduizhanga/vps-init/main/install.sh)
```

**改 SSH 或防火墙前，请保留当前连接，并确认能使用云厂商控制台。** 向导应用后会给出 3 步验证指引：保持当前窗口不断开、另开新终端测试 SSH 登录、确认能连上后在 3 分钟内回到原窗口输入 `y`。拒绝、超时或收到挂断、中断、终止信号时，脚本会尝试恢复本次配置。断电、强制杀进程或系统服务异常时无法保证恢复。新加的公钥会保留。

## 功能

### 1. 系统初始化

- 时区默认 `Asia/Singapore`，也可以指定其他时区，例如 `system Asia/Shanghai`
- 保留运行中的校时服务，必要时启动系统校时服务或安装 Chrony。没有运行中的 systemd 或 OpenRC 时跳过校时，容器请检查宿主机时间
- 批量补齐缺少的 curl、wget、git、vim、htop、unzip。APT 本地索引 10 分钟内有效且源配置未更新时自动跳过刷新，加快重复初始化；若安装失败会自动强制刷新源并重试
- 重复运行会自动跳过已完成的项目。有 flock 的系统会阻止本工具同时执行初始化、时区设置和系统更新
- `system` 成功返回 `0`，校时或工具安装失败时列出待处理项并返回 `3`。可排除原因后重跑。`system --check` 只检查本机状态，不测试软件源或网络

### 2. SSH 密钥登录

- 运行 `ssh --check` 可先做只读预览，检查配置目录、语法、当前登录策略、已有公钥和无公钥普通用户（非 root 下展示基础环境）
- 粘贴公钥或从 GitHub 账号导入；逐把校验、按指纹去重，误贴私钥会被拦下
- 关闭密码登录和键盘交互认证，root 只能用密钥登录。注意这对**所有用户**生效；还没配置公钥的普通用户会被列出来提醒
- 如果已经用 root 的公钥登录过这台服务器，可运行 `ssh --use-existing`。只有带 `command=`、`from=` 等选项的公钥时，工具无法确认普通登录可用，会停止。公钥路径含符号链接时也会停止
- 写入后用 `sshd -T -C` 检查当前 root 连接的规则、实际读取的公钥文件和单把公钥能否满足认证策略。校验失败会恢复本次运行前的配置
- 直接传入公钥、地址或 `--use-existing` 会立即应用，跳过确认和限时验证。请自行验证新连接，失败时在原窗口运行 `ssh --undo`

### 3. 防火墙

- 运行 `firewall --check`（可配合 `--allow`）可先做只读预览，查看当前防火墙、SSH 放行情况、受影响的监听端口及计划动作
- 只使用已安装的 UFW 或 Firewalld，不擅自安装
- 从当前连接读取 SSH 端口。控制台操作时，仅在 sshd 配置中端口唯一才自动选择
- 启用前列出可能受影响的监听端口，由你选择是否一并放行。缺少 `ss` 时会提醒手动核对
- 已知道业务端口时，可用 `firewall --allow 443 53/udp`。单独的数字表示 TCP。已有防火墙也可补放端口，所有请求都已满足时可在无终端环境直接返回成功
- 能识别已有的各种放行写法：`22`、`22/tcp`、`OpenSSH`、`limit`、Firewalld 的 `ssh` 服务
- 确认后再次核对端口策略。测试新连接失败时只撤销本次改动，包括本次启用的防火墙

> Docker 映射的端口通常绕过本机防火墙；云服务商的安全组需要在服务商控制台另外配置。

### 4. 系统更新

升级系统软件包，执行前需要确认（自动化场景可用 `update --yes`）。APT 软件源刷新失败时会终止升级并返回非零退出码。过程中不会弹出配置文件冲突等交互提示，需要重启时会提醒。

## 命令行用法

每个功能都可以直接用子命令运行，跳过菜单（菜单状态面板与 `status` 会并行收集系统、SSH、防火墙状态）：

```bash
I=https://raw.githubusercontent.com/dagenduizhanga/vps-init/main/install.sh

bash <(curl -fsSL $I) system --check                 # 只读预览系统初始化，也可在最后指定时区
bash <(curl -fsSL $I) system                         # 系统初始化（默认 Asia/Singapore）
bash <(curl -fsSL $I) system Asia/Shanghai           # 指定其他时区
bash <(curl -fsSL $I) ssh --check                    # 只读预览 SSH 检查与就绪状态
bash <(curl -fsSL $I) ssh                            # SSH 向导
bash <(curl -fsSL $I) ssh 'ssh-ed25519 AAAA…'        # 直接添加公钥并关闭密码登录，不提问
bash <(curl -fsSL $I) ssh gh:你的GitHub用户名        # 导入该账号的全部公钥
bash <(curl -fsSL $I) ssh --use-existing             # 已确认 root 能用现有公钥登录时使用
bash <(curl -fsSL $I) firewall --check               # 只读预览防火墙状态与待执行方案
bash <(curl -fsSL $I) firewall --check --allow 443   # 预览放行指定端口的方案
bash <(curl -fsSL $I) firewall
bash <(curl -fsSL $I) firewall --allow 443 53/udp    # 跳过选端口；有修改时仍需确认和新连接验证
bash <(curl -fsSL $I) update                         # 升级软件包（会先确认；--yes 跳过确认）
bash <(curl -fsSL $I) status                         # 并行查看系统、SSH、防火墙状态
```

自动化时建议先检查启动器下载是否成功，再执行。这样第一步网络失败也会返回非零退出码。

```bash
launcher=$(curl -qfsSL --proto '=https' --connect-timeout 10 --max-time 60 "$I") &&
  [[ -n $launcher ]] && bash -c "$launcher" install.sh system --check
```

### 撤销

```bash
bash <(curl -fsSL $I) ssh --undo       # 恢复原来的 SSH 登录方式（已添加的公钥保留）
bash <(curl -fsSL $I) firewall --undo  # 删除本工具添加的规则；防火墙是本工具启用的就一并关闭
```

如果防火墙关闭失败，SSH 放行规则会保留。某条规则删除失败时，修复报错原因后可再次运行 `firewall --undo` 继续撤销。Firewalld 的运行时和永久规则分别记录。

### 固定版本

默认运行 `main` 分支的最新代码。想让每台服务器跑同一份代码，可以固定到某个提交或标签：

```bash
VPS_INIT_REF=<提交或标签> bash <(curl -fsSL https://raw.githubusercontent.com/dagenduizhanga/vps-init/<提交或标签>/install.sh)
```

## 安全设计

- **交互确认**：SSH 向导、防火墙变更和常规系统更新会先确认。SSH 非交互参数及 `update --yes` 会跳过对应确认
- **只动自己的文件**：SSH 配置只写 `/etc/ssh/sshd_config.d/00-key-only.conf`，不改 `sshd_config`，也不覆盖别人的同名文件
- **先校验再生效**：校验失败自动回滚。修改记录保存在 `/var/lib/vps-init/`，撤销只还原本工具改过的内容
- **不删不猜**：不删除已有公钥和防火墙规则，不修改 SSH 端口，读不到端口时不猜默认值
- **输出可追溯**：软件包管理器等命令的完整输出写入 `/var/log/vps-init.log`

## 支持的系统

| 系统 | 支持情况 |
| --- | --- |
| Debian 11 / 12 / 13、Ubuntu 20.04 / 22.04 / 24.04 / 26.04、AlmaLinux 9 | CI 逐一测试 SSH、系统初始化及更新。防火墙另用 Ubuntu 虚拟机测试 |
| Rocky Linux 9 等其他 RHEL 9 系 | 预期与 AlmaLinux 9 相同，未单独测试 |
| 其他使用 APT / DNF / YUM / APK 的发行版 | 系统初始化、更新可用；SSH 模块需要 OpenSSH 8.2+，且 `sshd_config` 已包含 `sshd_config.d` |

需要 Bash 4+。远程运行需要 curl 或 GNU Wget、tar、gzip 和 mktemp。修改配置需要 root 权限。

## 开发

```bash
bash tests/smoke.sh                                    # 冒烟测试，不需要 root、不修改系统
sudo bash tests/ssh.sh                                 # 一次性容器或虚拟机：修改并测试真实 sshd 配置
sudo python3 tests/interactive.py                      # 一次性环境：测试真实 SSH 向导，防火墙用替身
sudo unshare --net -- python3 tests/firewall_real.py   # 真实 UFW：在隔离的网络命名空间里测试
sudo bash tests/system.sh                              # 系统模块：会改时区、装软件、升级系统，只在一次性环境运行
```

冒烟测试包含离线启动器测试，使用本地模拟下载。其余测试仅在一次性 Linux 环境运行。

```text
install.sh          远程启动器：下载源码到临时目录运行，结束后清理
vps-init.sh         命令入口与交互菜单
lib/common.sh       公共函数：界面输出、交互、任务执行、系统检测
modules/            system.sh · ssh.sh · firewall.sh，每个模块都能单独运行
tests/              冒烟、SSH、系统、交互、真实防火墙测试，以及测试替身
ssh-key-only.sh     旧版入口，等同于 ssh 子命令
```

设计约定见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)，版本变化见 [CHANGELOG.md](CHANGELOG.md)。

## 旧版命令

早期的 `ssh-key-only.sh` 命令继续可用，等同于 `ssh` 子命令：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/dagenduizhanga/vps-init/main/ssh-key-only.sh)
```

0.3.x 留下的 SSH 和防火墙修改记录，可以直接用新版本的 `--undo` 撤销。
