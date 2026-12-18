#!/usr/bin/env bash
# vps-init 公共函数库：版本、界面输出、交互、任务执行、系统检测。
# shellcheck disable=SC2034  # 颜色等变量供各模块使用

VPS_INIT_VERSION="0.7.0"
VPS_INIT_RAW="https://raw.githubusercontent.com/dagenduizhanga/vps-init/${VPS_INIT_REF:-main}"
VPS_INIT_LOG="${VPS_INIT_LOG:-/var/log/vps-init.log}"
IN_ROLLBACK=0
export PATH="$PATH:/usr/sbin:/sbin"

# ---------- 界面 ----------
# 只在终端里输出颜色（菜单调用模块取状态摘要时用 VPS_INIT_COLOR=1 传递），并遵循 NO_COLOR 约定
if [[ (-t 1 || ${VPS_INIT_COLOR:-} == 1) && -z ${NO_COLOR:-} ]]; then
  C_RED=$'\e[31m' C_GREEN=$'\e[32m' C_YELLOW=$'\e[33m' C_CYAN=$'\e[36m'
  C_DIM=$'\e[2m' C_BOLD=$'\e[1m' C_RESET=$'\e[0m'
else
  C_RED='' C_GREEN='' C_YELLOW='' C_CYAN='' C_DIM='' C_BOLD='' C_RESET=''
fi

log_info()  { printf '  %s\n' "$*"; }
log_ok()    { printf '  %s✓%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
log_warn()  { printf '  %s!%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
log_error() { printf '  %s✗%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
die()       { log_error "$*"; exit 1; }

ui_rule()    { printf '  %s%s%s\n' "$C_DIM" '──────────────────────────────────────────────' "$C_RESET"; }
ui_title()   { printf '\n  %s%s%s\n' "$C_BOLD" "$1" "$C_RESET"; ui_rule; [[ -z ${2:-} ]] || printf '  %s\n' "$2"; }
ui_step()    { printf '\n  %s[%s/%s]%s %s%s%s\n' "$C_CYAN" "$1" "$2" "$C_RESET" "$C_BOLD" "$3" "$C_RESET"; }
ui_section() { printf '\n  %s%s%s\n' "$C_BOLD" "$*" "$C_RESET"; }
ui_hint()    { printf '  %s提示：%s%s\n' "$C_DIM" "$*" "$C_RESET"; }
ui_good()    { printf '%s%s%s' "$C_GREEN" "$*" "$C_RESET"; }
ui_bad()     { printf '%s%s%s' "$C_YELLOW" "$*" "$C_RESET"; }

# 按显示宽度补齐（中文按 2 列计算），用于对齐「标签  内容」两栏
ui_pad() {
  local s=$1 width=$2 LC_ALL=C
  local ascii=${s//[^ -~]/}
  local w=$((${#ascii} + (${#s} - ${#ascii}) * 2 / 3))
  printf '%s%*s' "$s" $((width > w ? width - w : 0)) ''
}
ui_kv() { printf '  %s%s%s%s\n' "$C_DIM" "$(ui_pad "$1" 12)" "$C_RESET" "${2:-未知}"; }
ui_item() { printf '  %s%s%s  %s%s%s%s\n' "$C_CYAN" "$1" "$C_RESET" "$(ui_pad "$2" 16)" "$C_DIM" "${3:-}" "$C_RESET"; }

# 远程一键命令（提示用户时使用）；固定了版本时，提示里也带上同一个版本
cmd_hint() {
  [[ ${VPS_INIT_REF:-main} == main ]] || printf 'VPS_INIT_REF=%q ' "$VPS_INIT_REF"
  printf 'bash <(curl -fsSL %s/install.sh) %s' "$VPS_INIT_RAW" "$*"
}

# ---------- 交互 ----------
# 交互一律读写 /dev/tty，所以 curl ... | bash 也能正常提问
has_tty() { { : </dev/tty; } 2>/dev/null; }

# ask "提示"：输出用户输入；一次粘贴的多行内容会一起收下
ask() {
  local answer extra
  has_tty || die "需要交互终端；自动化场景请使用命令参数（--help 查看）"
  printf '  %s' "$1" >/dev/tty
  IFS= read -r answer </dev/tty || { printf '\n' >/dev/tty; die "已取消"; }
  while IFS= read -r -t 0.2 extra </dev/tty; do answer+=$'\n'$extra; done
  printf '%s' "$answer"
}

# confirm "问题" [y|n]：第二个参数是直接回车时的默认值，默认为否
confirm() {
  local default=${2:-n} hint='[y/N]' answer
  [[ $default == y ]] && hint='[Y/n]'
  answer=$(ask "$1 $hint ") || return 1
  answer=${answer%%$'\n'*}
  answer=${answer//[[:space:]]/}
  [[ ${answer:-$default} =~ ^[Yy]([Ee][Ss])?$ ]]
}

# 修改远程登录条件前登记恢复函数。只有明确完成后才解除保护。
guard_changes() {
  ROLLBACK_FN=$1
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'rollback_pending' EXIT
}

commit_changes() { trap - EXIT HUP INT TERM; }

rollback_pending() {
  local rc=$?
  IN_ROLLBACK=1
  trap - EXIT
  trap '' HUP INT TERM PIPE
  # 终端挂断或输出流失效后，改写日志文件（日志不可写时兜底到 /dev/null），确保恢复流程不中断
  if ((rc == 129)) || ! { : >&1; } 2>/dev/null; then
    if { : >>"$VPS_INIT_LOG"; } 2>/dev/null; then
      exec >>"$VPS_INIT_LOG" 2>&1 || exec >/dev/null 2>&1
    else
      exec >/dev/null 2>&1
    fi
  fi
  # 后台写规则的命令可能仍在执行，必须等它结束才能开始撤销。
  if [[ -n ${TASK_PID:-} ]]; then wait "$TASK_PID" 2>/dev/null || true; fi
  "$ROLLBACK_FN" || { log_error "自动恢复未完成，请保持当前连接，检查 /var/lib/vps-init/ 和日志"; exit 1; }
}

# 直接从终端限时读取，避免父进程收到信号后仍在等待命令替换中的 read。
verify_connection() {
  local timeout=${VPS_INIT_VERIFY_TIMEOUT:-180} time_label answer rc=0
  [[ $timeout =~ ^[1-9][0-9]*$ ]] || timeout=180
  if ((timeout >= 60 && timeout % 60 == 0)); then
    time_label="$((timeout / 60)) 分钟"
  else
    time_label="${timeout} 秒"
  fi
  log_warn "先别关闭这个窗口！请按以下步骤验证（${time_label}内未确认将自动撤销）："
  log_info "1. 保持当前窗口不断开"
  log_info "2. 另开一个新终端测试 SSH 登录"
  log_info "3. 确认能连上后回到本窗口输入 y"
  printf '  %s（回答 n 会立即撤销） [y/N] ' "$1" >/dev/tty || return 1
  read -r -t "$timeout" answer </dev/tty || rc=$?
  if ((rc > 128)); then
    printf '\n' >/dev/tty 2>/dev/null || true
    log_warn "等待超时（${time_label}），正在自动撤销本次配置…"
    return 1
  elif ((rc != 0)); then
    return 1
  fi
  [[ $answer =~ ^[Yy]([Ee][Ss])?$ ]]
}

# ---------- 任务执行 ----------
# run_task "描述" 命令…：命令输出写入日志，界面只显示进度和结果；失败时仅展示本次任务日志末尾
run_task() {
  local desc=$1 rc=0 i=0 start_sec=$SECONDS elapsed=0 start_line=0 log_target=$VPS_INIT_LOG
  local -a spin=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
  shift
  if [[ $log_target == */* && ! -d ${log_target%/*} ]] && is_root; then
    mkdir -p -- "${log_target%/*}" 2>/dev/null || true
  fi
  if ! { printf '\n==> %s  %s\n' "$(date '+%F %T')" "$*" >>"$log_target"; } 2>/dev/null; then
    if ((IN_ROLLBACK)); then
      log_target=/dev/null
    else
      log_error "无法写入日志：$VPS_INIT_LOG"
      return 1
    fi
  elif [[ -r $log_target ]]; then
    start_line=$(wc -l <"$log_target" 2>/dev/null || echo 0)
    start_line=${start_line//[[:space:]]/}
    [[ $start_line =~ ^[0-9]+$ ]] || start_line=0
  fi
  "$@" >>"$log_target" 2>&1 </dev/null &
  TASK_PID=$!
  if [[ -t 1 ]]; then
    while kill -0 "$TASK_PID" 2>/dev/null; do
      elapsed=$((SECONDS - start_sec))
      if ((elapsed >= 2)); then
        printf '\r\e[K  %s%s%s %s %s(%ds)%s' "$C_CYAN" "${spin[i++ % 10]}" "$C_RESET" "$desc" "$C_DIM" "$elapsed" "$C_RESET"
      else
        printf '\r\e[K  %s%s%s %s' "$C_CYAN" "${spin[i++ % 10]}" "$C_RESET" "$desc"
      fi
      sleep 0.15 2>/dev/null || sleep 1
    done
    if ((i > 0)); then
      printf '\r\e[K'
    fi
  fi
  wait "$TASK_PID" || rc=$?
  TASK_PID=''
  elapsed=$((SECONDS - start_sec))
  if ((rc == 0)); then
    if ((elapsed >= 2)); then
      log_ok "${desc} ${C_DIM}(${elapsed}s)${C_RESET}"
    else
      log_ok "$desc"
    fi
  else
    log_error "$desc 失败（完整日志：${log_target}）"
    if [[ $log_target != /dev/null && -r $log_target ]]; then
      tail -n +"$((start_line + 1))" "$log_target" | tail -n 15 | sed 's/^/      /' >&2
    fi
  fi
  return "$rc"
}

# ---------- 系统检测 ----------
command_exists() { command -v "$1" >/dev/null 2>&1; }
is_root() { [[ ${EUID:-$(id -u)} -eq 0 ]]; }
require_root() {
  [[ $OSTYPE == linux* ]] || die "仅支持在 Linux 上修改配置"
  is_root || die "请使用 root 运行"
}

# 同一模块的应用和撤销共用一把锁，子命令退出时由内核释放。
lock_module() {
  command_exists flock || return 0
  [[ -d /run/lock ]] || install -d -m 755 /run/lock
  exec 9>>"/run/lock/vps-init-$1.lock"
  flock -n 9 || die "另一个 $1 配置任务正在运行"
}

detect_os() {
  local release=/etc/os-release
  [[ -r $release ]] || release=/usr/lib/os-release
  if [[ ! -r $release ]]; then OS_ID=unknown OS_NAME=$(uname -s); return 0; fi
  # shellcheck source=/dev/null
  . "$release"
  OS_ID=${ID:-unknown} OS_NAME=${PRETTY_NAME:-${ID:-Linux}}
}

detect_primary_ip() {
  local out='' ip_addr=''
  if command_exists ip; then
    out=$(ip -4 route get 1.1.1.1 2>/dev/null || true)
    if [[ -n $out ]]; then
      ip_addr=$(awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}' <<<"$out")
    fi
    if [[ -z $ip_addr ]]; then
      out=$(ip -6 route get 2606:4700:4700::1111 2>/dev/null || true)
      if [[ -n $out ]]; then
        ip_addr=$(awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}' <<<"$out")
      fi
    fi
    if [[ -z $ip_addr ]]; then
      ip_addr=$(ip -o -4 addr show scope global 2>/dev/null | awk '$3 == "inet" {sub(/\/.*/, "", $4); print $4; exit}' || true)
    fi
    if [[ -z $ip_addr ]]; then
      ip_addr=$(ip -o -6 addr show scope global 2>/dev/null | awk '$3 == "inet6" {sub(/\/.*/, "", $4); print $4; exit}' || true)
    fi
  fi
  if [[ -z $ip_addr ]] && command_exists hostname; then
    ip_addr=$(hostname -I 2>/dev/null | awk '{print $1}' || true)
  fi
  [[ -z $ip_addr ]] || printf '%s\n' "$ip_addr"
  return 0
}

port_number() {
  [[ $1 =~ ^[0-9]{1,5}$ ]] || return 1
  local n=$((10#$1))
  ((n >= 1 && n <= 65535)) || return 1
  printf '%s\n' "$n"
}

# 没有当前连接时，只有 sshd 的端口唯一才能确定要放行哪个。
detect_ssh_port() {
  local port='' extra
  if [[ -n ${SSH_CONNECTION:-} ]]; then
    read -r _ _ _ port extra <<<"$SSH_CONNECTION"
    [[ -z $extra ]] || return 1
  elif command_exists sshd; then
    port=$(sshd -T 2>/dev/null | awk 'tolower($1) == "port" && !seen[$2]++ {print $2}') || return 1
  fi
  port_number "$port"
}
