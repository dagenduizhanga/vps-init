#!/usr/bin/env bash
# 冒烟测试：语法、命令入口、帮助与状态输出、公共函数。不需要 root，也不会修改系统。
set -Eeuo pipefail
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
export NO_COLOR=1

fail_count=0
check() {
  local name=$1
  shift
  if "$@" >/dev/null 2>&1; then printf '  ✓ %s\n' "$name"; else printf '  ✗ %s\n' "$name"; fail_count=$((fail_count + 1)); fi
}
contains() { grep -qF -- "$2" <<<"$1"; }
is() { [[ $1 == "$2" ]]; }

for script in "$REPO"/install.sh "$REPO"/vps-init.sh "$REPO"/ssh-key-only.sh "$REPO"/lib/*.sh "$REPO"/modules/*.sh "$REPO"/tests/*.sh; do
  check "语法：${script#"$REPO"/}" bash -n "$script"
done

# shellcheck source=lib/common.sh
source "$REPO/lib/common.sh"
check "--version 与代码中的版本一致" is "$(bash "$REPO/vps-init.sh" --version)" "vps-init $VPS_INIT_VERSION"
help=$(bash "$REPO/vps-init.sh" --help)
for cmd in system ssh firewall update status; do check "帮助里有 $cmd 命令" contains "$help" "$cmd"; done
check "默认时区为 Asia/Singapore" contains "$help" "默认 Asia/Singapore"
preview=$(VPS_INIT_LOG=/dev/null/invalid bash "$REPO/vps-init.sh" system --check 2>&1)
check "无需 root 即可预览初始化" contains "$preview" "初始化预览（只读）"
check "预览沿用默认时区" contains "$preview" "Asia/Singapore"
ssh_preview=$(VPS_INIT_LOG=/dev/null/invalid bash "$REPO/vps-init.sh" ssh --check 2>&1)
check "无需 root 即可只读预览 SSH" contains "$ssh_preview" "SSH 密钥登录预览（只读）"
fw_preview=$(VPS_INIT_LOG=/dev/null/invalid bash "$REPO/vps-init.sh" firewall --check 2>&1)
check "无需 root 即可只读预览防火墙" contains "$fw_preview" "防火墙预览（只读）"
check "预览拒绝路径穿越" bash -c "bash '$REPO/vps-init.sh' system --check ../UTC; [[ \$? != 0 ]]"
check "未知命令返回 2" bash -c "bash '$REPO/vps-init.sh' no-such-command; [[ \$? == 2 ]]"
for module in system ssh firewall; do check "模块 $module 有帮助" bash "$REPO/modules/$module.sh" --help; done
check "旧入口 ssh-key-only.sh 转发到模块" contains "$(bash "$REPO/ssh-key-only.sh" --help)" "--undo"

status=$(bash "$REPO/vps-init.sh" status 2>&1)
for section in 系统 SSH 防火墙 时区 自动校时; do check "状态页包含「${section}」" contains "$status" "$section"; done

check "中文按 2 列对齐" is "$(ui_pad 防火墙 10)|" "防火墙    |"
check "中英混排对齐" is "$(ui_pad 'root 登录' 12)|" "root 登录   |"
check "SSH 端口取自当前连接" is "$(SSH_CONNECTION='198.51.100.10 54321 192.0.2.20 2222' detect_ssh_port)" 2222
check "前导零按十进制处理" is "$(port_number 00089)" 89
mixed_case_port() ( sshd() { printf 'Port 2222\nport 2222\n'; }; unset SSH_CONNECTION; is "$(detect_ssh_port)" 2222; )
check "sshd -T 兼容不同大小写并去重" mixed_case_port
multiple_ports() ( sshd() { printf 'port 22\nPort 2222\n'; }; unset SSH_CONNECTION; ! detect_ssh_port; )
check "控制台遇到多个 SSH 端口时拒绝猜测" multiple_ports
check "端口无效时拒绝猜测" bash -c "source '$REPO/lib/common.sh'; PATH=/nonexistent; SSH_CONNECTION='1 2 3 99999' detect_ssh_port; [[ \$? != 0 ]]"
check "PATH 无效时 detect_primary_ip 正常返回 0" bash -c "source '$REPO/lib/common.sh'; PATH=/nonexistent; out=\$(detect_primary_ip); [[ \$? == 0 && -z \$out ]]"

# shellcheck disable=SC2317,SC2329,SC2030,SC2031
ip_hostname_fallback() (
  local work PATH=$PATH
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  cat >"$work/hostname" <<'EOF'
#!/bin/sh
echo '198.51.100.42 2001:db8::1 '
EOF
  chmod +x "$work/hostname"
  PATH=$work:/bin:/usr/bin
  command_exists() { [[ $1 == hostname ]]; }
  is "$(detect_primary_ip)" "198.51.100.42"
)
check "缺少 ip 时 detect_primary_ip 回退到 hostname -I" ip_hostname_fallback

# shellcheck disable=SC2030,SC2031
rollback_log_resilience() (
  local ran_file VPS_INIT_LOG
  ran_file=$(mktemp) || return 1
  trap 'rm -f -- "$ran_file"' EXIT
  rm -f -- "$ran_file"
  VPS_INIT_LOG=/dev/null/invalid
  IN_ROLLBACK=1
  run_task "恢复测试" touch "$ran_file" >/dev/null 2>&1 && [[ -e $ran_file ]]
)
check "回滚阶段日志不可写时 run_task 仍能执行恢复命令" rollback_log_resilience

# shellcheck disable=SC2030,SC2031
task_log_isolation() (
  local log err_out rc=0 VPS_INIT_LOG
  log=$(mktemp) || return 1
  trap 'rm -f -- "$log"' EXIT
  VPS_INIT_LOG=$log
  run_task "前置任务" echo "PREVIOUS_NOISE" >/dev/null 2>&1 || return 1
  err_out=$(run_task "失败任务" bash -c 'echo "REAL_FAIL_LINE"; exit 1' 2>&1 >/dev/null) || rc=$?
  ((rc != 0)) && contains "$err_out" "REAL_FAIL_LINE" && ! contains "$err_out" "PREVIOUS_NOISE"
)
check "run_task 失败仅展示本次任务的错误日志" task_log_isolation

lock_concurrent_reject() (
  local lock_name="smoke-test-$$"
  local lock_file="/run/lock/vps-init-${lock_name}.lock"
  local rc=0 err=''
  trap 'rm -f -- "$lock_file"' EXIT
  lock_module "$lock_name"
  err=$(bash -c 'source "$1"; lock_module "$2"' bash "$REPO/lib/common.sh" "$lock_name" 2>&1) || rc=$?
  ((rc != 0)) && contains "$err" "另一个 ${lock_name} 配置任务正在运行"
)
if command_exists flock && { is_root || [[ -d /run/lock && -w /run/lock ]]; }; then
  check "lock_module 拒绝同模块并发运行" lock_concurrent_reject
else
  printf '  - 跳过 lock_module 并发测试（缺少 flock 或 /run/lock 不可写）\n'
fi

# 在子 shell 中替换所有写操作，验证初始化分支。
# shellcheck disable=SC2317,SC2329  # 这些函数由系统模块调用
clock_case() (
  # shellcheck source=modules/system.sh
  source "$REPO/modules/system.sh"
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
  source "$REPO/modules/system.sh"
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
  ' bash "$REPO/lib/common.sh" || rc=$?
  [[ $rc == 129 ]] && grep -q '恢复完成' "$log"
)
check "终端关闭后恢复命令仍能写入日志" hangup

# shellcheck disable=SC2317,SC2329,SC2034
interrupted_rules() (
  # shellcheck source=modules/firewall.sh
  source "$REPO/modules/firewall.sh" --help >/dev/null
  run_task() { :; }
  save_state() { :; }
  BACKEND=ufw S_RULES='22/tcp 443/tcp 8443/tcp 53/udp'
  IFS=''
  revert 0 8443/tcp 53/udp
  [[ $S_RULES == '22/tcp 443/tcp' ]]
)
check "输入中断留下空 IFS 时，逐条清理本次规则并保留旧记录" interrupted_rules

# shellcheck disable=SC2317,SC2329,SC2034
system_apt_cache_tests() (
  local work calls VPS_INIT_LOG
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  mkdir -p "$work/lists" "$work/sources.list.d"
  # shellcheck source=modules/system.sh
  source "$REPO/modules/system.sh"
  VPS_INIT_LOG=$work/vps-init.log
  export VPS_INIT_LOG
  APT_LISTS_DIR=$work/lists
  APT_SOURCES_LIST=$work/sources.list
  APT_SOURCES_DIR=$work/sources.list.d
  PM=apt

  ! apt_cache_fresh || return 1
  touch -d '10 minutes ago' "$work/sources.list"
  touch "$work/lists/deb_InRelease"
  apt_cache_fresh || return 1
  touch -d '15 minutes ago' "$work/lists/deb_InRelease"
  ! apt_cache_fresh || return 1
  touch -d '2 minutes ago' "$work/lists/deb_InRelease"
  touch "$work/sources.list"
  ! apt_cache_fresh || return 1

  calls=$work/calls
  apt-get() { echo "$*" >>"$calls"; }
  apt_cache_fresh() { return 0; }
  APT_REFRESHED=0 APT_CACHE_SKIPPED=0
  pkg_refresh
  ((APT_REFRESHED == 1 && APT_CACHE_SKIPPED == 1)) || return 1
  [[ ! -e $calls ]] || return 1

  apt_cache_fresh() { return 1; }
  APT_REFRESHED=0 APT_CACHE_SKIPPED=0
  pkg_refresh
  ((APT_REFRESHED == 1 && APT_CACHE_SKIPPED == 0)) || return 1
  grep -q '^update ' "$calls" || return 1

  : >"$calls"
  apt-get() {
    echo "$*" >>"$calls"
    if [[ $1 == install && ! -e $work/retried ]]; then
      touch "$work/retried"
      return 100
    fi
    return 0
  }
  apt_cache_fresh() { return 0; }
  APT_REFRESHED=0 APT_CACHE_SKIPPED=0
  pkg_refresh
  pkg_install vim
  [[ $(sed -n '1s/ .*//p; 2s/ .*//p; 3s/ .*//p' "$calls") == $'install\nupdate\ninstall' ]]
)
check "APT 索引缓存跳过刷新、过期刷新及失败强制重试" system_apt_cache_tests

# shellcheck disable=SC2317,SC2329,SC2034
firewall_ufw_tests() (
  local work rc=0 added_mode=exact
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  # shellcheck source=modules/firewall.sh
  source "$REPO/modules/firewall.sh" --help >/dev/null
  BACKEND=ufw
  PROBE_VALID=0
  unset SSH_CONNECTION

  ufw() {
    case "$*" in
      status)
        cat <<'EOF'
Status: active

To                         Action      From
--                         ------      ----
22/tcp                     ALLOW IN    Anywhere
80/tcp                     ALLOW IN    Anywhere on eth0
22/tcp (v6)                ALLOW IN    Anywhere (v6)
EOF
        ;;
      'show added')
        if [[ $added_mode == exact ]]; then
          printf "ufw allow 22/tcp\n"
        else
          printf "ufw allow 22/tcp comment 'admin managed'\n"
        fi
        ;;
      '--force delete allow 22/tcp')
        touch "$work/deleted_22"
        ;;
      *) return 1 ;;
    esac
  }

  read_firewall
  allows 22/tcp || return 1
  allows 80/tcp || rc=$?
  ((rc == 2)) || return 1

  PROBE_VALID=1
  PROBE_UFW_OUT=$'Status: active\n\nTo Action From\n-- ------ ----\n22/tcp ALLOW IN Anywhere on eth0'
  read_firewall
  rc=0
  allows 22/tcp || rc=$?
  ((rc == 2)) || return 1

  added_mode=commented
  delete_rule 22/tcp
  [[ ! -e $work/deleted_22 ]] || return 1

  added_mode=exact
  delete_rule 22/tcp
  [[ -e $work/deleted_22 ]]
)
check "UFW 解析 ALLOW IN Anywhere、限定网卡规则及仅删除精确规则" firewall_ufw_tests

# shellcheck disable=SC2317,SC2329,SC2034
firewall_ufw_partial_status_fail() (
  local out
  # shellcheck source=modules/firewall.sh
  source "$REPO/modules/firewall.sh" --help >/dev/null

  command_exists() { [[ $1 == ufw ]]; }
  ufw() {
    case "$*" in
      status)
        printf 'Status: active\n'
        return 4
        ;;
      *) return 1 ;;
    esac
  }

  detect_backend
  [[ $BACKEND == ufw ]] || return 1
  ((PROBE_VALID == 0)) || return 1
  [[ -z $PROBE_UFW_OUT ]] || return 1

  ! read_firewall 2>/dev/null || return 1

  is_root() { return 0; }
  out=$(summary)
  contains "$out" "UFW · 状态读取失败" || return 1

  ufw() {
    case "$*" in
      status) printf 'Status: inactive\n'; return 0 ;;
      'show added') return 1 ;;
      *) return 1 ;;
    esac
  }
  detect_backend
  ((PROBE_VALID == 1)) || return 1
  ! read_firewall 2>/dev/null
)
check "UFW 状态或规则命令非零退出时不缓存残缺输出" firewall_ufw_partial_status_fail

# shellcheck disable=SC2317,SC2329,SC2034
firewall_ufw_range_and_list_tests() (
  local rc=0 mode=active_range
  # shellcheck source=modules/firewall.sh
  source "$REPO/modules/firewall.sh" --help >/dev/null
  BACKEND=ufw PROBE_VALID=0
  unset SSH_CONNECTION

  ufw() {
    case "$mode:$*" in
      'active_range:status')
        cat <<'EOF'
Status: active

To                         Action      From
--                         ------      ----
2200:2300/tcp              ALLOW IN    192.0.2.0/24
EOF
        ;;
      'active_list:status')
        cat <<'EOF'
Status: active

To                         Action      From
--                         ------      ----
22,2222/tcp                ALLOW       192.0.2.0/24
EOF
        ;;
      'active_deny:status')
        cat <<'EOF'
Status: active

To                         Action      From
--                         ------      ----
2200:2300/tcp              DENY        Anywhere
EOF
        ;;
      *:status)
        printf 'Status: inactive\n'
        ;;
      'inactive_range:show added')
        printf 'ufw allow from 192.0.2.0/24 to any port 2200:2300 proto tcp\n'
        ;;
      'inactive_list:show added')
        printf 'ufw allow from 192.0.2.0/24 to any port 22,2222 proto tcp\n'
        ;;
      'inactive_dst_port:show added')
        printf 'ufw allow to 192.0.2.20 port 2222 proto tcp\n'
        ;;
      *) return 1 ;;
    esac
  }

  for mode in active_range active_list active_deny inactive_range inactive_list inactive_dst_port; do
    PROBE_VALID=0
    read_firewall || return 1
    rc=0
    allows 2222/tcp || rc=$?
    ((rc == 2)) || return 1
    rc=0
    allows 2222/udp || rc=$?
    ((rc == 1)) || return 1
    rc=0
    allows 8080/tcp || rc=$?
    ((rc == 1)) || return 1
  done
  mode=active_range
  read_firewall || return 1
  ! (plan_allows 2222/tcp) 2>/dev/null
)
check "UFW 识别端口范围与逗号列表并拒绝扩为全局放行" firewall_ufw_range_and_list_tests

# shellcheck disable=SC2317,SC2329,SC2034
firewall_ufw_all_port_scoped_and_state_change() (
  local work rc=0 case_mode=''
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  # shellcheck source=modules/firewall.sh
  source "$REPO/modules/firewall.sh" --help >/dev/null
  VPS_INIT_LOG=$work/vps-init.log
  STATE_DIR=$work/state
  STATE=$STATE_DIR/firewall.state
  LEGACY_STATE=$STATE_DIR/firewall-rule
  BACKEND=ufw PROBE_VALID=0 S_RULES='' S_ENABLED=0 RUN_RULES=()
  unset SSH_CONNECTION

  ufw() {
    case "$case_mode:$*" in
      'active_any:status')
        cat <<'EOF'
Status: active

To                         Action      From
--                         ------      ----
Anywhere                   ALLOW IN    192.0.2.0/24
EOF
        ;;
      'active_iface:status')
        cat <<'EOF'
Status: active

To                         Action      From
--                         ------      ----
Anywhere on wg0            ALLOW IN    Anywhere
EOF
        ;;
      'inactive_from:status' | 'inactive_iface:status' | 'flipped_inactive:status')
        printf 'Status: inactive\n'
        ;;
      'inactive_from:show added')
        printf 'ufw allow from 192.0.2.0/24\n'
        ;;
      'inactive_iface:show added')
        printf 'ufw allow in on wg0\n'
        ;;
      'flipped_inactive:show added')
        printf 'ufw allow 22/tcp\n'
        ;;
      *) return 1 ;;
    esac
  }

  for case_mode in active_any active_iface inactive_from inactive_iface; do
    PROBE_VALID=0
    read_firewall || return 1
    rc=0
    allows 2222/tcp || rc=$?
    ((rc == 2)) || return 1
  done

  # 写入前 UFW 状态从已启用翻转为未启用时，add_rule 必须中止且不改变 ACTIVE
  case_mode=flipped_inactive
  ACTIVE=1
  rc=0
  add_rule 443/tcp 2>/dev/null || rc=$?
  ((rc != 0 && ACTIVE == 1))
)
check "UFW 识别全端口来源/网卡限定规则，且写入前状态翻转即中止" firewall_ufw_all_port_scoped_and_state_change

# shellcheck disable=SC2317,SC2329,SC2034
firewall_save_state_rm_failure() (
  local work rc=0
  work=$(mktemp -d) || return 1
  trap 'command rm -rf -- "$work"' EXIT
  # shellcheck source=modules/firewall.sh
  source "$REPO/modules/firewall.sh" --help >/dev/null
  STATE_DIR=$work/state
  STATE=$STATE_DIR/firewall.state
  LEGACY_STATE=$STATE_DIR/firewall-rule
  mkdir -p "$STATE_DIR"
  echo 'backend=ufw' >"$STATE"
  S_ENABLED=0 S_RULES=''

  rm() { return 1; }
  save_state 2>/dev/null || rc=$?
  unset -f rm
  ((rc != 0))
)
check "save_state 清理状态文件失败时返回非零错误" firewall_save_state_rm_failure

# shellcheck disable=SC2317,SC2329,SC2034
firewall_fwd_add_live_and_cache_validation() (
  local work list_mode=no_ports ext_added=0
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  # shellcheck source=modules/firewall.sh
  source "$REPO/modules/firewall.sh" --help >/dev/null
  VPS_INIT_LOG=$work/vps-init.log
  STATE_DIR=$work/state
  STATE=$STATE_DIR/firewall.state
  LEGACY_STATE=$STATE_DIR/firewall-rule
  BACKEND=firewalld ZONE=public ACTIVE=1 S_RULES='' S_ENABLED=0 RUN_RULES=()

  firewall-cmd() {
    case "$*" in
      '--zone=public --list-all')
        case $list_mode in
          no_ports) printf 'public (active)\n  services: ssh\n' ;;
          fail) return 1 ;;
          ok) printf 'public (active)\n  services: ssh\n  ports: 443/tcp\n' ;;
        esac
        ;;
      '--permanent --zone=public --list-all')
        printf 'public\n  services: ssh\n  ports: 443/tcp\n'
        ;;
      '--permanent --zone=public --query-port=2222/tcp' | '--zone=public --query-port=2222/tcp')
        ((ext_added)) && return 0 || return 1
        ;;
      '--permanent --zone=public --add-port=2222/tcp' | '--zone=public --add-port=2222/tcp')
        touch "$work/added_2222"
        return 0
        ;;
      *) return 1 ;;
    esac
  }

  list_mode=no_ports
  ! load_fwd_cache || return 1
  ((FWD_CACHE_VALID == 0)) || return 1

  list_mode=fail
  ! load_fwd_cache || return 1
  ((FWD_CACHE_VALID == 0)) || return 1

  list_mode=ok
  load_fwd_cache || return 1
  ((FWD_CACHE_VALID == 1)) || return 1

  ext_added=1
  add_rule 2222/tcp || return 1
  ((FWD_CACHE_VALID == 0)) || return 1
  [[ -z $S_RULES && ${#RUN_RULES[@]} == 0 && ! -e $STATE && ! -e $work/added_2222 ]]
)
check "Firewalld 校验 --list-all 输出且 add_rule 绕过过期缓存" firewall_fwd_add_live_and_cache_validation

# shellcheck disable=SC2317,SC2329,SC2034
firewall_fwd_cache_tests() (
  local work qlog
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  qlog=$work/queries
  # shellcheck source=modules/firewall.sh
  source "$REPO/modules/firewall.sh" --help >/dev/null
  BACKEND=firewalld ZONE=public ACTIVE=1

  firewall-cmd() {
    case "$*" in
      '--zone=public --list-all')
        cat <<'EOF'
public (active)
  services: ssh http
  ports: 443/tcp 8000-8010/tcp
EOF
        ;;
      '--permanent --zone=public --list-all')
        cat <<'EOF'
public
  services: ssh
  ports: 443/tcp
EOF
        ;;
      '--zone=public --query-port=8005/tcp')
        echo "$*" >>"$qlog"
        return 0
        ;;
      '--zone=public --query-port=9999/tcp')
        echo "$*" >>"$qlog"
        return 1
        ;;
      *)
        echo "$*" >>"$qlog"
        return 1
        ;;
    esac
  }

  load_fwd_cache || return 1
  ((FWD_CACHE_VALID == 1)) || return 1
  fwd_allows runtime 443/tcp || return 1
  fwd_allows runtime 22/tcp || return 1
  [[ ! -e $qlog ]] || return 1
  ! fwd_allows permanent 8005/tcp || return 1
  [[ ! -e $qlog ]] || return 1
  fwd_allows runtime 8005/tcp || return 1
  ! fwd_allows runtime 9999/tcp || return 1
  grep -qF -- '--query-port=8005/tcp' "$qlog" && grep -qF -- '--query-port=9999/tcp' "$qlog"
)
check "Firewalld 区域缓存精确匹配、ssh 服务及端口范围回退" firewall_fwd_cache_tests

# shellcheck disable=SC2317,SC2329,SC2034
ssh_add_keys_once() (
  local work calls
  work=$(mktemp -d) || return 1
  trap 'rm -rf -- "$work"' EXIT
  calls=$work/calls
  # shellcheck source=modules/ssh.sh
  source "$REPO/modules/ssh.sh" --help >/dev/null
  ssh-keygen() {
    echo "$*" >>"$calls"
    printf '256 SHA256:fp_%s key@host (ED25519)\n' "$(wc -l <"$calls" | tr -d ' ')"
  }
  add_keys $'ssh-ed25519 AAAA1 user1\nssh-ed25519 AAAA2 user2' >/dev/null
  [[ $(wc -l <"$calls" | tr -d ' ') == 2 ]] && ((${#KEYS[@]} == 2 && ${#KEY_FPS[@]} == 2))
)
check "ssh add_keys 每把公钥只调用一次 ssh-keygen" ssh_add_keys_once

# shellcheck disable=SC2317,SC2329,SC2034
ssh_drop_written_rollback() {
  local work rc=0 ok=0
  work=$(mktemp -d) || return 1
  bash -s "$REPO" "$work" >/dev/null 2>&1 <<'EOF' || rc=$?
set -Eeuo pipefail
REPO=$1 work=$2
# shellcheck source=modules/ssh.sh
source "$REPO/modules/ssh.sh" --help >/dev/null
ROOT_HOME=$work/root
AUTH=$work/root/.ssh/authorized_keys
DROP=$work/sshd_config.d/00-key-only.conf
STATE=$work/state
KEYS=('ssh-ed25519 AAAA test@host')
KEY_FPS=('SHA256:testfp')
list_auth() { :; }
has_login_key() { return 0; }
save_original() { install -d -m 700 "$STATE"; echo vps-init-ssh >"$STATE/managed"; return 1; }
reload_sshd() { touch "$work/reloaded"; }
apply
EOF
  ((rc != 0)) && [[ ! -e $work/state && ! -e $work/reloaded && ! -e $work/sshd_config.d/00-key-only.conf ]] && ok=1
  rm -rf -- "$work"
  ((ok))
}
check "ssh apply 未写入配置前失败时清理状态且不重载 sshd" ssh_drop_written_rollback

printf '\n冒烟测试%s\n' "$( ((fail_count == 0)) && echo '全部通过' || echo "失败 $fail_count 项")"
((fail_count == 0))

bash "$REPO/tests/bootstrap.sh"
