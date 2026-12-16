#!/usr/bin/env bash
# 冒烟测试：语法、命令入口、帮助与状态输出、公共函数。不需要 root，也不会修改系统。
set -Eeuo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
export NO_COLOR=1

fail_count=0
check() {
  local name=$1
  shift
  if "$@" >/dev/null 2>&1; then printf '  ✓ %s\n' "$name"; else printf '  ✗ %s\n' "$name"; fail_count=$((fail_count + 1)); fi
}
contains() { grep -qF -- "$2" <<<"$1"; }
is() { [[ $1 == "$2" ]]; }

for script in "$ROOT"/install.sh "$ROOT"/vps-init.sh "$ROOT"/ssh-key-only.sh "$ROOT"/lib/*.sh "$ROOT"/modules/*.sh "$ROOT"/tests/*.sh; do
  check "语法：${script#"$ROOT"/}" bash -n "$script"
done

# shellcheck source=lib/common.sh
source "$ROOT/lib/common.sh"
check "--version 与代码中的版本一致" is "$(bash "$ROOT/vps-init.sh" --version)" "vps-init $VPS_INIT_VERSION"
help=$(bash "$ROOT/vps-init.sh" --help)
for cmd in system ssh firewall update status; do check "帮助里有 $cmd 命令" contains "$help" "$cmd"; done
check "默认时区为 Asia/Singapore" contains "$help" "默认 Asia/Singapore"
preview=$(VPS_INIT_LOG=/dev/null/invalid bash "$ROOT/vps-init.sh" system --check 2>&1)
check "无需 root 即可预览初始化" contains "$preview" "初始化预览（只读）"
check "预览沿用默认时区" contains "$preview" "Asia/Singapore"
check "预览拒绝路径穿越" bash -c "bash '$ROOT/vps-init.sh' system --check ../UTC; [[ \$? != 0 ]]"
check "未知命令返回 2" bash -c "bash '$ROOT/vps-init.sh' no-such-command; [[ \$? == 2 ]]"
for module in system ssh firewall; do check "模块 $module 有帮助" bash "$ROOT/modules/$module.sh" --help; done
check "旧入口 ssh-key-only.sh 转发到模块" contains "$(bash "$ROOT/ssh-key-only.sh" --help)" "--undo"

status=$(bash "$ROOT/vps-init.sh" status 2>&1)
for section in 系统 SSH 防火墙 时区 自动校时; do check "状态页包含「${section}」" contains "$status" "$section"; done

check "中文按 2 列对齐" is "$(ui_pad 防火墙 10)|" "防火墙    |"
check "中英混排对齐" is "$(ui_pad 'root 登录' 12)|" "root 登录   |"
check "SSH 端口取自当前连接" is "$(SSH_CONNECTION='198.51.100.10 54321 192.0.2.20 2222' detect_ssh_port)" 2222
check "前导零按十进制处理" is "$(port_number 00089)" 89
mixed_case_port() ( sshd() { printf 'Port 2222\nport 2222\n'; }; unset SSH_CONNECTION; is "$(detect_ssh_port)" 2222; )
check "sshd -T 兼容不同大小写并去重" mixed_case_port
multiple_ports() ( sshd() { printf 'port 22\nPort 2222\n'; }; unset SSH_CONNECTION; ! detect_ssh_port; )
check "控制台遇到多个 SSH 端口时拒绝猜测" multiple_ports
check "端口无效时拒绝猜测" bash -c "source '$ROOT/lib/common.sh'; PATH=/nonexistent; SSH_CONNECTION='1 2 3 99999' detect_ssh_port; [[ \$? != 0 ]]"

# 在子 shell 中替换所有写操作，验证初始化分支。
# shellcheck disable=SC2317,SC2329  # 这些函数由系统模块调用
clock_case() (
  # shellcheck source=modules/system.sh
  source "$ROOT/modules/system.sh"
  clock_manager() { echo "$mock_manager"; }
  clock_active() { [[ $active == yes ]]; }
  run_task() { exit 40; }
  start_chrony() { exit 41; }
  timedatectl() { exit 42; }
  local mock_manager=$1 active=$2
  enable_time_sync
)
check "无服务管理器时不安装 Chrony" clock_case none no
check "现有校时服务运行时不重启或另装" clock_case systemd yes
check "OpenRC 已校时时也不重复设置" clock_case openrc yes

# shellcheck disable=SC2317,SC2329
partial_init() (
  # shellcheck source=modules/system.sh
  source "$ROOT/modules/system.sh"
  require_root() { :; }
  lock_module() { :; }
  set_timezone() { :; }
  enable_time_sync() { return 1; }
  install_tools() { tools_ran=1; return 1; }
  local rc=0 tools_ran=0
  initialize || rc=$?
  ((tools_ran == 1 && rc == 3))
)
check "校时失败仍处理工具，部分完成返回 3" partial_init

hangup() (
  local log rc=0
  log=$(mktemp) || return 1
  trap 'rm -f -- "$log"' EXIT
  VPS_INIT_LOG=$log bash -c '
    source "$1"
    restore() { echo "恢复服务" && echo "恢复完成" >&2; }
    guard_changes restore
    exec 1>&- 2>&-
    kill -HUP "$$"
  ' bash "$ROOT/lib/common.sh" || rc=$?
  [[ $rc == 129 ]] && grep -q '恢复完成' "$log"
)
check "终端关闭后恢复命令仍能写入日志" hangup

# shellcheck disable=SC2317,SC2329,SC2034
interrupted_rules() (
  # shellcheck source=modules/firewall.sh
  source "$ROOT/modules/firewall.sh" --help >/dev/null
  run_task() { :; }
  save_state() { :; }
  BACKEND=ufw S_RULES='22/tcp 443/tcp 8443/tcp 53/udp'
  IFS=''
  revert 0 8443/tcp 53/udp
  [[ $S_RULES == '22/tcp 443/tcp' ]]
)
check "输入中断留下空 IFS 时，逐条清理本次规则并保留旧记录" interrupted_rules

printf '\n冒烟测试%s\n' "$( ((fail_count == 0)) && echo '全部通过' || echo "失败 $fail_count 项")"
((fail_count == 0))

bash "$ROOT/tests/bootstrap.sh"
