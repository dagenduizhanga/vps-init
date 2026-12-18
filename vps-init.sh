#!/usr/bin/env bash
# vps-init 统一入口：交互菜单与子命令。
set -Eeuo pipefail
ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
source "$ROOT_DIR/lib/common.sh"

usage() {
  cat <<EOF
vps-init $VPS_INIT_VERSION — 新 VPS 初始化工具

用法：vps-init.sh [命令]

  （无参数）             打开交互菜单
  system [时区]          系统初始化：时区（默认 Asia/Singapore）、自动校时、常用工具
  system --check [时区]  预览初始化，仅读取本机状态，不修改配置
  ssh [公钥]             可传入公钥、gh:用户名 或 HTTPS 地址；--use-existing 复用已有公钥，--undo 撤销
  ssh --check            预览 SSH 密钥登录检查，不修改配置
  firewall               放行 SSH 后启用防火墙；--allow 443 53/udp 指定额外端口，--undo 撤销
  firewall --check       预览防火墙状态与待放行端口，不修改配置
  update [--yes]         升级系统软件包（需要确认；--yes 用于自动化）
  status                 查看系统、SSH、防火墙状态
  --version              显示版本

远程运行：$(cmd_hint '[命令]')
EOF
}

module() { bash "$ROOT_DIR/modules/$1.sh" "${@:2}"; }

# 并行执行多个模块子命令并按参数顺序输出 NUL 分隔结果；在子 shell 内管理临时目录与信号，不覆盖外层 trap。
collect_parallel() {
  local subcmd=$1
  shift
  local -a mods=("$@")
  (
    local tmp_dir i pid
    local -a pids=()
    tmp_dir=$(mktemp -d) || exit 1
    # shellcheck disable=SC2317,SC2329  # 由 EXIT / 信号 trap 间接调用
    cleanup() { rm -rf -- "$tmp_dir"; }
    trap cleanup EXIT
    trap 'cleanup; exit 130' INT
    trap 'cleanup; exit 143' TERM
    for i in "${!mods[@]}"; do
      module "${mods[i]}" "$subcmd" >"$tmp_dir/$i" 2>"$tmp_dir/$i.err" &
      pids+=("$!")
    done
    for pid in "${pids[@]}"; do
      wait "$pid" || true
    done
    for i in "${!mods[@]}"; do
      [[ ! -s $tmp_dir/$i.err ]] || cat -- "$tmp_dir/$i.err" >&2
      [[ ! -s $tmp_dir/$i ]] || cat -- "$tmp_dir/$i"
      printf '\0'
    done
  )
}

show_status() {
  local item=''
  while IFS= read -r -d '' item; do
    printf '%s' "$item"
  done < <(collect_parallel status system ssh firewall)
  printf '\n'
}

header() {
  local sys_sum='' ssh_sum='' fw_sum='' item=''
  local -a summaries=()
  detect_os
  printf '\n  %svps-init%s %sv%s%s\n' "$C_BOLD" "$C_RESET" "$C_DIM" "$VPS_INIT_VERSION" "$C_RESET"
  ui_rule
  ui_kv "主机" "${HOSTNAME:-未知} · $OS_NAME"
  if is_root; then
    while IFS= read -r -d '' item; do
      summaries+=("${item%$'\n'}")
    done < <(collect_parallel summary system ssh firewall)
    sys_sum=${summaries[0]:-}
    ssh_sum=${summaries[1]:-}
    fw_sum=${summaries[2]:-}
    ui_kv "SSH" "$ssh_sum"
    ui_kv "防火墙" "$fw_sum"
    ui_kv "时间" "$sys_sum"
    if [[ $ssh_sum == *密码登录开启中* ]]; then
      ui_kv "建议" "新机推荐顺序：1 系统初始化 → 2 SSH 密钥登录 → 3 防火墙"
    elif [[ $fw_sum == *未启用* ]]; then
      ui_kv "建议" "SSH 已加固，建议继续 3 启用防火墙"
    elif [[ $sys_sum == *UTC* ]]; then
      ui_kv "建议" "安全项已就绪，可按需运行 1 调整时区与工具"
    else
      ui_kv "建议" "$(ui_good '基础配置已就绪') · 可按需查看 5 详细状态或 4 更新系统"
    fi
  else
    sys_sum=$(module system summary) || sys_sum=''
    ui_kv "时间" "$sys_sum"
    ui_kv "提示" "$(ui_bad '当前不是 root，只能查看状态（请用 root 或 sudo 运行）')"
  fi
  ui_rule
}

pause() {
  printf '\n  %s按回车返回菜单%s' "$C_DIM" "$C_RESET" >/dev/tty
  read -r _ </dev/tty || true
}

# 在菜单中运行模块：模块出错、取消或按 Ctrl-C，都回到菜单
run_in_menu() {
  local rc=0
  module "$@" || rc=$?
  if ((rc != 0)); then
    printf '\n'
    log_warn "操作未完成或已取消（退出码：${rc}）"
  fi
  pause
}

restore_int_trap() {
  if [[ -n ${1:-} ]]; then
    eval "$1"
  else
    trap - INT
  fi
}

show_menu() {
  local choice notice='' old_int_trap root_tag=''
  has_tty || die "交互菜单需要终端；也可以直接使用子命令，见 --help"
  export VPS_INIT_COLOR=1 # 让模块输出的状态摘要也带颜色
  is_root || root_tag=' (需 root)'
  old_int_trap=$(trap -p INT)
  trap 'printf "\n"' INT
  while :; do
    printf '\e[H\e[2J'
    header
    ui_item 1 "系统初始化" "时区(默认 Asia/Singapore)、自动校时、常用工具  [自动]${root_tag}"
    ui_item 2 "SSH 密钥登录" "安装公钥，关闭所有用户密码登录  [需验证]${root_tag}"
    ui_item 3 "防火墙" "放行 SSH 后启用，可选业务端口  [需验证]${root_tag}"
    ui_item 4 "系统更新" "升级全部软件包  [需确认]${root_tag}"
    ui_item 5 "详细状态" "查看硬件、网络、SSH 与防火墙详情"
    ui_item 0 "退出"
    if [[ -n $notice ]]; then
      printf '\n'
      log_warn "$notice"
      notice=''
    fi
    printf '\n'
    choice=$(ask "请选择 [0-5]：") || { restore_int_trap "$old_int_trap"; return 0; }
    case ${choice//[[:space:]]/} in
      1) run_in_menu system init ;;
      2) run_in_menu ssh ;;
      3) run_in_menu firewall ;;
      4) run_in_menu system update ;;
      5) show_status; pause ;;
      0 | q | Q) restore_int_trap "$old_int_trap"; return 0 ;;
      '') ;;
      *) notice="请输入 0 到 5 之间的数字（或输入 q 退出）" ;;
    esac
  done
}

main() {
  local cmd=${1:-menu}
  (($#)) && shift
  case $cmd in
    menu) show_menu ;;
    system) module system "$@" ;;
    update) module system update "$@" ;;
    ssh) module ssh "$@" ;;
    firewall | security) module firewall "$@" ;;
    status) show_status ;;
    -h | --help | help) usage ;;
    -v | --version | version) echo "vps-init $VPS_INIT_VERSION" ;;
    *) log_error "未知命令：$cmd"; usage >&2; exit 2 ;;
  esac
}

main "$@"
