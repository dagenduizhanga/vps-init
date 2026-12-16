#!/usr/bin/env bash
# vps-init 公共函数库：版本、界面输出、交互、任务执行、系统检测。
# shellcheck disable=SC2034  # 颜色等变量供各模块使用

VPS_INIT_VERSION="0.6.0"
VPS_INIT_RAW="https://raw.githubusercontent.com/dagenduizhanga/vps-init/${VPS_INIT_REF:-main}"
VPS_INIT_LOG="${VPS_INIT_LOG:-/var/log/vps-init.log}"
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

ui_rule()  { printf '  %s%s%s\n' "$C_DIM" '──────────────────────────────────────────────' "$C_RESET"; }
ui_title() { printf '\n  %s%s%s\n' "$C_BOLD" "$1" "$C_RESET"; ui_rule; [[ -z ${2:-} ]] || printf '  %s\n' "$2"; }
ui_step()  { printf '\n  %s[%s/%s]%s %s%s%s\n' "$C_CYAN" "$1" "$2" "$C_RESET" "$C_BOLD" "$3" "$C_RESET"; }
ui_good()  { printf '%s%s%s' "$C_GREEN" "$*" "$C_RESET"; }
ui_bad()   { printf '%s%s%s' "$C_YELLOW" "$*" "$C_RESET"; }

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
  [[ ${VPS_INIT_REF:-main} == main ]] || printf 'VPS_INIT_REF=%s ' "$VPS_INIT_REF"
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
  trap - EXIT
  trap '' HUP INT TERM PIPE
  # 终端挂断后，写入失效的终端会让服务命令也报错。恢复过程改写日志。
  if ((rc == 129)); then
    exec >>"$VPS_INIT_LOG" 2>&1 || exec >/dev/null 2>&1
  fi
  # 后台写规则的命令可能仍在执行，必须等它结束才能开始撤销。
  if [[ -n ${TASK_PID:-} ]]; then wait "$TASK_PID" 2>/dev/null || true; fi
  "$ROLLBACK_FN" || { log_error "自动恢复未完成，请保持当前连接，检查 /var/lib/vps-init/ 和日志"; exit 1; }
}

# 直接从终端限时读取，避免父进程收到信号后仍在等待命令替换中的 read。
verify_connection() {
  local answer
  log_warn "先别关闭这个窗口！请另开终端验证 SSH 登录。3 分钟内未确认将撤销本次配置。"
  printf '  %s（回答 n 会立即撤销） [y/N] ' "$1" >/dev/tty || return 1
  IFS= read -r -t 180 answer </dev/tty || return 1
  [[ $answer =~ ^[Yy]([Ee][Ss])?$ ]]
}

# ---------- 任务执行 ----------
# run_task "描述" 命令…：命令输出写入日志，界面只显示进度和结果；失败时展示日志末尾
run_task() {
  local desc=$1 rc=0 i=0
  local -a spin=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
  shift
  printf '\n==> %s  %s\n' "$(date '+%F %T')" "$*" >>"$VPS_INIT_LOG" ||
    { log_error "无法写入日志：$VPS_INIT_LOG"; return 1; }
  "$@" >>"$VPS_INIT_LOG" 2>&1 </dev/null &
  TASK_PID=$!
  if [[ -t 1 ]]; then
    while kill -0 "$TASK_PID" 2>/dev/null; do
      printf '\r  %s%s%s %s' "$C_CYAN" "${spin[i++ % 10]}" "$C_RESET" "$desc"
      sleep 0.1
    done
    printf '\r\e[K'
  fi
  wait "$TASK_PID" || rc=$?
  TASK_PID=''
  if ((rc == 0)); then
    log_ok "$desc"
  else
    log_error "$desc 失败（完整日志：${VPS_INIT_LOG}）"
    tail -n 12 "$VPS_INIT_LOG" | sed 's/^/      /' >&2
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
  if [[ ! -r $release ]]; then OS_ID=unknown OS_NAME=$(uname -s); return; fi
  # shellcheck source=/dev/null
  . "$release"
  OS_ID=${ID:-unknown} OS_NAME=${PRETTY_NAME:-${ID:-Linux}}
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
