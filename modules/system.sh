#!/usr/bin/env bash
# 系统初始化：时区、自动校时、常用工具；系统更新单独执行并需要确认。
set -Eeuo pipefail
MODULE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
source "$MODULE_DIR/../lib/common.sh"

DEFAULT_TZ=Asia/Singapore
TOOLS=(curl wget git vim htop unzip)
MISSING=()
APT_REFRESHED=0
APT_OPTS=(-o DPkg::Lock::Timeout=60 -o Acquire::Retries=2)

usage() {
  cat <<EOF
用法：system.sh [命令]

  init [时区]      一键初始化：时区（默认 ${DEFAULT_TZ}）、自动校时、补齐常用工具（默认命令）
  --check [时区]   预览初始化，不安装软件、不修改配置，无需 root
  update [--yes]   升级全部软件包（需要确认；--yes 用于自动化，跳过确认）
  timezone [时区]  只设置时区
  status           查看系统状态
EOF
}

# ---------- 软件包 ----------
pkg_manager() {
  local m
  for m in apt-get dnf yum apk; do
    if command_exists "$m"; then echo "${m%-get}"; return; fi
  done
  echo none
}

pkg_install() {
  case $PM in
    apt) DEBIAN_FRONTEND=noninteractive apt-get install -y -q "${APT_OPTS[@]}" "$@" ;;
    dnf) dnf install -y -q "$@" ;;
    yum) yum install -y -q "$@" ;;
    apk) apk add -q "$@" ;;
    *) echo "不支持的包管理器" >&2; return 1 ;;
  esac
}

# APT 安装前刷新一次软件源；失败也继续，用本地缓存尝试安装
pkg_refresh() {
  [[ $PM == apt ]] && ((APT_REFRESHED == 0)) || return 0
  run_task "刷新软件源" apt-get update -q -o Acquire::Retries=2 || log_warn "软件源刷新失败，继续尝试安装"
  APT_REFRESHED=1
}

# ---------- 时区与校时 ----------
current_tz() {
  local tz=''
  command_exists timedatectl && tz=$(timedatectl show -p Timezone --value 2>/dev/null || true)
  [[ -n $tz ]] || tz=$(readlink -f /etc/localtime 2>/dev/null | sed -n 's|.*/zoneinfo/||p' || true)
  printf '%s' "${tz:-未知}"
}

# 检查时区名；系统还没装时区数据时只检查格式，装好后再确认
check_tz() {
  local magic=''
  if [[ $1 =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$ ]]; then
    [[ -d /usr/share/zoneinfo ]] || return 0
    if [[ -f /usr/share/zoneinfo/$1 ]] && IFS= read -r -N 4 magic <"/usr/share/zoneinfo/$1" &&
      [[ $magic == TZif ]]; then return 0; fi
  fi
  die "无效的时区：$1（例如 Asia/Singapore、Asia/Shanghai）"
}

set_timezone() {
  local zone=$1 current
  if [[ ! -d /usr/share/zoneinfo ]]; then
    pkg_refresh
    run_task "安装时区数据 tzdata" pkg_install tzdata || die "安装 tzdata 失败，无法设置时区"
    check_tz "$zone"
  fi
  current=$(current_tz)
  if [[ $current == "$zone" ]]; then
    log_ok "时区已经是 $zone"
    return 0
  fi
  if ! { command_exists timedatectl && timedatectl set-timezone "$zone" 2>/dev/null; }; then
    ln -snf "/usr/share/zoneinfo/$zone" /etc/localtime
    [[ ! -f /etc/timezone ]] || echo "$zone" >/etc/timezone
  fi
  [[ /etc/localtime -ef /usr/share/zoneinfo/$zone || $(current_tz) == "$zone" ]] ||
    die "时区设置后校验未通过，请检查 /etc/localtime"
  log_ok "时区已设置为 ${zone}（原来是 ${current}）"
}

clock_manager() {
  if [[ -d /run/systemd/system ]] && command_exists systemctl; then echo systemd
  elif [[ -d /run/openrc ]] && command_exists rc-service && command_exists rc-update; then echo openrc
  else echo none; fi
}

clock_active() {
  case $1 in
    systemd) systemctl is-active --quiet chrony chronyd systemd-timesyncd ntp ntpd ntpsec 2>/dev/null ;;
    openrc) rc-service chronyd status >/dev/null 2>&1 || rc-service ntpd status >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

start_chrony() {
  if [[ $1 == systemd ]]; then
    systemctl enable --now chrony 2>/dev/null || systemctl enable --now chronyd 2>/dev/null
  elif [[ $1 == openrc ]]; then
    rc-update add chronyd default >/dev/null 2>&1 && rc-service chronyd start
  else
    return 1
  fi
}

enable_time_sync() {
  local manager
  manager=$(clock_manager)
  if [[ $manager == none ]]; then
    log_warn "未发现运行中的 systemd 或 OpenRC，已跳过校时。容器请检查宿主机时间"
    return 0
  fi
  if clock_active "$manager"; then log_ok "校时服务已运行，无需修改"; return 0; fi
  if ! command_exists chronyd; then
    if [[ $manager == systemd ]] && command_exists timedatectl && timedatectl set-ntp true 2>/dev/null &&
      [[ $(timedatectl show -p NTP --value 2>/dev/null) == yes ]]; then
      log_ok "已通过系统服务开启自动校时"
      return 0
    fi
    pkg_refresh
    run_task "安装 Chrony" pkg_install chrony || return 1
  fi
  start_chrony "$manager" || return 1
  log_ok "自动校时已开启（Chrony）"
}

time_sync_text() {
  local manager
  manager=$(clock_manager)
  if command_exists timedatectl && [[ $(timedatectl show -p NTPSynchronized --value 2>/dev/null) == yes ]]; then
    ui_good 已同步
  elif command_exists timedatectl && [[ $(timedatectl show -p NTP --value 2>/dev/null) == yes ]]; then
    printf '已开启，等待首次同步'
  elif command_exists chronyc && chronyc tracking >/dev/null 2>&1; then
    ui_good 'Chrony 运行中'
  elif [[ $manager == none ]]; then
    printf '无本机校时服务管理器'
  elif clock_active "$manager"; then
    printf '服务运行中'
  else
    ui_bad 未开启
  fi
}

# ---------- 常用工具 ----------
find_missing_tools() {
  local tool
  MISSING=()
  for tool in "${TOOLS[@]}"; do command_exists "$tool" || MISSING+=("$tool"); done
}

install_tools() {
  local tool
  local -a failed=()
  find_missing_tools
  if ((${#MISSING[@]} == 0)); then
    log_ok "常用工具已经齐全：${TOOLS[*]}"
    return 0
  fi
  if [[ ${PM:-} == none ]]; then log_warn "没有支持的包管理器，未能安装：${MISSING[*]}"; return 1; fi
  pkg_refresh
  # 常见情况只运行一次包管理器。部分成功或有包不可用时，只补装仍缺少的命令。
  if ((${#MISSING[@]} > 1)); then
    run_task "批量安装 ${MISSING[*]}" pkg_install "${MISSING[@]}" || log_warn "将逐项补装仍缺少的工具"
  fi
  for tool in "${MISSING[@]}"; do
    command_exists "$tool" && continue
    { run_task "安装 $tool" pkg_install "$tool" && command_exists "$tool"; } || failed+=("$tool")
  done
  if ((${#failed[@]})); then
    log_warn "未能安装：${failed[*]}"
    if [[ ${PM:-} == dnf || ${PM:-} == yum ]]; then log_info "请检查已启用的软件源是否包含所需软件包（如 EPEL）"; fi
    return 1
  fi
}

# ---------- 命令 ----------
preview() {
  local zone=${1:-$DEFAULT_TZ} manager current
  check_tz "$zone"
  detect_os
  current=$(current_tz)
  manager=$(clock_manager)
  find_missing_tools
  ui_title "初始化预览（只读）" "$OS_NAME · 包管理器 $PM"
  [[ $PM != none ]] || log_warn "未找到支持的包管理器，无法自动安装软件"
  if [[ $current == "$zone" ]]; then ui_kv "时区" "$zone · 无需修改"
  else ui_kv "时区" "$current → $zone"; fi
  [[ -d /usr/share/zoneinfo ]] || log_info "需要安装 tzdata 才能校验并设置时区"
  if [[ $manager == none ]]; then ui_kv "自动校时" "无 systemd / OpenRC，跳过"
  elif clock_active "$manager"; then ui_kv "自动校时" "服务已运行，无需修改"
  else ui_kv "自动校时" "启用校时服务，必要时安装 Chrony"; fi
  if ((${#MISSING[@]})); then ui_kv "缺少工具" "${MISSING[*]}"
  else ui_kv "常用工具" "已齐全"; fi
}

initialize() {
  local zone=${1:-$DEFAULT_TZ} pending=''
  require_root
  check_tz "$zone"
  lock_module system
  detect_os
  ui_title "系统初始化" "$OS_NAME · 时区 $zone · 自动校时 · 常用工具（已完成的项目自动跳过）"

  ui_step 1 3 "时区"
  set_timezone "$zone"

  ui_step 2 3 "自动校时"
  enable_time_sync || pending='自动校时'

  ui_step 3 3 "常用工具"
  install_tools || pending+="${pending:+、}常用工具"

  printf '\n'
  if [[ -n $pending ]]; then
    log_warn "初始化部分完成，待处理：${pending}。检查 $VPS_INIT_LOG 后可重新运行"
    return 3
  fi
  log_ok "初始化完成 · 时区 $(current_tz) · 校时 $(time_sync_text)"
}

update_system() {
  (($# == 0)) || { (($# == 1)) && [[ $1 == -y || $1 == --yes ]]; } ||
    die "用法：update [--yes]"
  require_root
  [[ $PM != none ]] || die "不支持当前系统的包管理器"
  ui_title "系统更新" "升级全部软件包。可能包含内核更新，相关服务会自动重启。"
  if (($# == 0)); then
    has_tty || die "没有交互终端；自动更新请显式使用 update --yes"
    confirm "开始更新？" || { log_info "已取消，系统没有任何修改"; return 0; }
  fi
  lock_module system
  printf '\n'
  case $PM in
    apt)
      run_task "刷新软件源" apt-get update -q --error-on=any -o Acquire::Retries=2 || die "软件源刷新失败，已停止升级"
      # 输出写入日志，必须避免任何交互提示：保留现有配置文件、自动重启受影响的服务
      run_task "升级软件包（可能需要几分钟）" env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a \
        apt-get -y -q "${APT_OPTS[@]}" -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade
      ;;
    dnf) run_task "升级软件包（可能需要几分钟）" dnf -y -q upgrade ;;
    yum) run_task "升级软件包（可能需要几分钟）" yum -y -q update ;;
    apk) { run_task "刷新软件源" apk update -q && run_task "升级软件包" apk upgrade -q; } || exit 1 ;;
  esac
  log_ok "系统更新完成"
  if [[ -f /var/run/reboot-required ]] ||
    { command_exists needs-restarting && ! needs-restarting -r >/dev/null 2>&1; }; then
    log_warn "需要重启才能使用新内核，确认服务都正常后运行 reboot"
  fi
}

uptime_text() {
  local seconds
  read -r seconds _ </proc/uptime
  seconds=${seconds%.*}
  printf '%d 天 %d 小时 %d 分' $((seconds / 86400)) $((seconds % 86400 / 3600)) $((seconds % 3600 / 60))
}

primary_ip() {
  command_exists ip || return 1
  { ip -4 route get 1.1.1.1 2>/dev/null || ip -6 route get 2606:4700:4700::1111 2>/dev/null; } |
    awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}'
}

status() {
  detect_os
  ui_title "系统"
  ui_kv "主机名" "${HOSTNAME:-未知}"
  ui_kv "系统" "$OS_NAME · $(uname -m)"
  ui_kv "内核" "$(uname -r)"
  ui_kv "IP 地址" "$(primary_ip 2>/dev/null || true)"
  [[ ! -r /proc/uptime ]] || ui_kv "运行时间" "$(uptime_text)"
  [[ ! -r /proc/loadavg ]] || ui_kv "负载" "$(cut -d' ' -f1-3 /proc/loadavg)"
  [[ ! -r /proc/meminfo ]] || ui_kv "内存" "$(awk '/^MemTotal/ {t = $2} /^MemAvailable/ {a = $2} END {printf "已用 %.1fG / 共 %.1fG", (t - a) / 1048576, t / 1048576}' /proc/meminfo)"
  ui_kv "磁盘 /" "$(df -hP / | awk 'NR == 2 {print "已用 " $3 " / 共 " $2 "（" $5 "）"}')"
  ui_kv "时区" "$(current_tz)"
  ui_kv "自动校时" "$(time_sync_text)"
}

summary() { printf '%s · 自动校时 %s\n' "$(current_tz)" "$(time_sync_text)"; }

main() {
  local cmd=${1:-init}
  (($#)) && shift
  PM=$(pkg_manager)
  case $cmd in
    --check) (($# <= 1)) || die "用法：system --check [时区]"; preview "$@" ;;
    init) (($# <= 1)) || die "用法：system [时区]"; initialize "$@" ;;
    update) update_system "$@" ;;
    timezone)
      (($# <= 1)) || die "用法：timezone [时区]"
      require_root
      check_tz "${1:-$DEFAULT_TZ}"
      lock_module system
      set_timezone "${1:-$DEFAULT_TZ}"
      ;;
    status) status ;;
    summary) summary ;;
    -h | --help) usage ;;
    *)
      if [[ $cmd == */* || $cmd == UTC || -f /usr/share/zoneinfo/$cmd ]]; then
        (($# == 0)) || die "用法：system [时区]"
        initialize "$cmd"
      else
        log_error "未知命令：$cmd"; usage >&2; exit 2
      fi
      ;;
  esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
