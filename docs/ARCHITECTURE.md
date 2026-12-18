# vps-init 架构与约定

## 目标

用 Bash 实现轻量、模块化的 VPS 初始化工具。交互菜单、命令行和单独运行的模块共用一套公共函数，不引入额外的运行时依赖。

## 结构

| 路径 | 职责 |
| --- | --- |
| `install.sh` | 远程启动器：按 `VPS_INIT_REF`（默认 `main`）下载源码到临时目录运行，结束后清理；不做任何系统修改 |
| `vps-init.sh` | 命令入口、交互菜单、状态面板（通过 `collect_parallel` 并行汇总模块输出） |
| `lib/common.sh` | 版本号、界面输出（颜色、对齐、步骤）、交互（`ask` / `confirm`）、`run_task`、系统检测 |
| `modules/*.sh` | 各功能模块，可单独运行；统一提供 `--check`（只读预览）、`status`（详细状态）、`summary`（菜单面板的一行摘要）、`--help` |
| `tests/` | `smoke.sh`（无需 root）、`ssh.sh`（真实 sshd）、`system.sh`（真实包管理器）、`interactive.py`（pexpect 交互）、`firewall_real.py`（真实 UFW / Firewalld）、`stubs/`（测试替身） |
| `ssh-key-only.sh` | 旧版入口，转发到 `ssh` 模块 |

## 模块约定

1. **风险分级**：低风险、可重复、容易验证的配置（时区、校时、补装工具）自动执行；改变登录方式、网络策略或整机软件的操作（SSH、防火墙、系统更新）必须先列出方案，再显式确认。
2. **保护远程连接**。改写 sshd 配置或防火墙前调用 `guard_changes` 注册本次恢复函数。交互向导要求在限时内（默认 180 秒，可通过 `VPS_INIT_VERIFY_TIMEOUT` 调整）验证新连接。明确接受后用 `commit_changes` 解除保护，其他退出路径由 EXIT 执行恢复（`IN_ROLLBACK=1` 时即使日志不可写也自动兜底到 `/dev/null`，避免恢复流程中断；`ssh` 模块仅在 `DROP_WRITTEN=1` 时重载 sshd）。非交互 SSH 命令在校验和重载成功后直接提交。SIGKILL 和断电无法触发 EXIT。
3. **只改自己的东西**：写入前确认目标文件不存在或由本工具生成；修改记录保存在 `/var/lib/vps-init/<模块>/`，撤销只还原记录里的内容。已有的公钥、防火墙规则一律不删。`--check` 预览保持严格只读，不创建目录或写日志。
4. **先校验再生效**：写临时文件后原子替换；生效前做语法和最终值校验，失败时恢复原状。
5. **不猜测**：拿不到关键信息（例如 SSH 端口）时停止并说明原因，不用默认值代替。
6. **输出**：界面只显示步骤和结果；外部命令的完整输出通过 `run_task` 写入 `/var/log/vps-init.log`，耗时 2 秒以上的任务展示计时，失败时仅展示本次任务在日志中的末尾输出。
7. **交互**：一律通过 `/dev/tty` 读写，保证 `curl … | bash` 也能提问；没有终端时明确报错，不卡住、不默认同意。
8. **兼容**：状态文件格式变更时，新版本必须能读取并撤销旧版本留下的记录。
9. 菜单只放面向目标的入口，不把同一目标拆成多个选项；细分参数通过子命令提供。

防火墙状态中的无后缀端口兼容 0.3.x 和 0.4.x。Firewalld 运行期间补齐的规则带有 `@runtime` 或 `@permanent` 后缀。添加规则前先原子写入记录，撤销时核对规则是否存在，逐条移除已经处理的记录。`enabled=2` 表示运行前服务已设为开机自启，但尚未启动，撤销时只需停止服务。

## 测试

- 每个修改系统的分支（应用、撤销、回滚、拒绝）都应有行为测试，而不只是检查帮助文字。
- `tests/smoke.sh` 包含无需 root 的三模块只读预览、公共函数、`run_task` 隔离与回滚兜底、并发锁、APT 缓存与重试、UFW/Firewalld 解析、SSH 公钥校验与未写入回滚等测试，再调用 `tests/bootstrap.sh` 模拟远程下载成功、失败、wget 回退和压缩包不完整。
- `tests/ssh.sh` 在 CI 的 Debian、Ubuntu、AlmaLinux 容器内运行，具体版本见 `.github/workflows/ci.yml`。另在 Ubuntu 主机上测试真实 systemd 重载。
- `tests/system.sh` 在同样的容器里实际执行初始化和系统更新，覆盖 APT / DNF、缺少 tzdata、缺少 EPEL 等情况。
- `tests/interactive.py` 的防火墙部分使用 `tests/stubs` 里的替身，覆盖各种交互分支；`tests/firewall_real.py` 在 CI 虚拟机上用真实的 UFW 和 Firewalld 跑启用、复查、撤销和测试失败回滚。

## 发布

改动先提交到独立分支，CI 全部通过后以 Pull Request 合并到 `main`。版本号在 `lib/common.sh` 中维护，变更记录写入 `CHANGELOG.md`。
