#!/usr/bin/env bash
# 防火墙：先确保 SSH 端口放行，再启用 UFW / Firewalld。只做必要的修改，支持只读预览和撤销。
set -Eeuo pipefail
MODULE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
source "$MODULE_DIR/../lib/common.sh"

STATE_DIR=/var/lib/vps-init/security
STATE=$STATE_DIR/firewall.state
LEGACY_STATE=$STATE_DIR/firewall-rule # 0.3.x 的记录：三行，依次是后端、端口、区域

BACKEND='' ZONE='' PORT='' UFW_RULES='' ACTIVE=0 RULE_ZONE=''
PROBE_UFW_OUT='' PROBE_FWD_ACTIVE=0 PROBE_VALID=0
FWD_CACHE_VALID=0 FWD_RT_PORTS='' FWD_RT_SVCS='' FWD_PM_PORTS='' FWD_PM_SVCS=''
S_ENABLED=0 S_RULES=''          # 状态记录：防火墙是否由本工具启用、本工具添加的规则
RUN_ENABLED=0 RUN_RULES=()       # 本次运行做的修改，测试失败时只撤销这些
RULES=()
SCAN_BLOCKED=() SCAN_NAMES=() SCAN_DOCKER=() SCAN_PODMAN=() SCAN_SCOPED=()

usage() {
  cat <<EOF
用法：firewall.sh [命令]

  （无参数）       检查防火墙；需要修改时列出方案并询问
  --check          预览防火墙状态与待执行方案（只读，可配合 --allow）
  --allow 端口…    指定额外放行的端口（如 443 53/udp），跳过选端口，仍验证新连接
  status           查看防火墙状态
  --undo           撤销本工具做过的防火墙修改
EOF
}

invalidate_cache() {
  PROBE_VALID=0
  FWD_CACHE_VALID=0
}

# ---------- 检测 ----------
# 选用哪套防火墙：优先已启用的；都没启用时优先 UFW
# 直接设置 BACKEND 并缓存探测输出，避免在子 shell 中丢失缓存。
detect_backend() {
  local ufw_out='' ufw_ok=0 fwd_rc=0
  BACKEND=none
  PROBE_UFW_OUT=''
  PROBE_FWD_ACTIVE=0
  PROBE_VALID=0
  if command_exists ufw; then
    if ufw_out=$(LC_ALL=C ufw status 2>/dev/null) &&
      [[ $ufw_out == 'Status: active'* || $ufw_out == 'Status: inactive'* ]]; then
      ufw_ok=1
      if [[ $ufw_out == 'Status: active'* ]]; then
        BACKEND=ufw
        PROBE_UFW_OUT=$ufw_out
        PROBE_VALID=1
        return 0
      fi
    fi
  fi
  if command_exists firewall-cmd; then
    if firewall-cmd --state >/dev/null 2>&1; then
      BACKEND=firewalld
      PROBE_FWD_ACTIVE=1
      PROBE_VALID=1
      return 0
    else
      fwd_rc=$?
    fi
  fi
  if command_exists ufw; then
    BACKEND=ufw
    if ((ufw_ok)); then
      PROBE_UFW_OUT=$ufw_out
      PROBE_VALID=1
    fi
  elif command_exists firewall-cmd; then
    BACKEND=firewalld
    if ((fwd_rc == 252)); then
      PROBE_FWD_ACTIVE=0
      PROBE_VALID=1
    fi
  fi
}

backend() {
  detect_backend
  echo "$BACKEND"
}

is_active() {
  case $1 in
    ufw) [[ $(LC_ALL=C ufw status 2>/dev/null) == 'Status: active'* ]] ;;
    firewalld) firewall-cmd --state >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

backend_name() { case $1 in ufw) echo UFW ;; firewalld) echo Firewalld ;; *) echo 无 ;; esac; }

# Firewalld 区域：运行中取当前 SSH 连接入站网卡所在的区域，否则取默认区域
fwd_zone() {
  local iface zone
  if ((!ACTIVE)); then
    firewall-offline-cmd --get-default-zone
    return $?
  fi
  if [[ -n ${SSH_CONNECTION:-} ]] && command_exists ip; then
    iface=$(ip route get "${SSH_CONNECTION%% *}" 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')
    if [[ -n $iface ]] && zone=$(firewall-cmd --get-zone-of-interface="$iface" 2>/dev/null); then
      echo "$zone"
      return 0
    fi
  fi
  firewall-cmd --get-default-zone
}

# 运行时与永久规则可以由不同的人维护，查询、添加、撤销都区分两层。
fwd_cmd() {
  local scope=$1
  shift
  case $scope in
    runtime) firewall-cmd --zone="$ZONE" "$@" ;;
    permanent) firewall-cmd --permanent --zone="$ZONE" "$@" ;;
    offline) firewall-offline-cmd --zone="$ZONE" "$@" ;;
    *) return 2 ;;
  esac
}

parse_fwd_list_all() {
  awk '
    /^[[:space:]]*services:/ {
      has_svcs = 1
      sub(/^[[:space:]]*services:[[:space:]]*/, "")
      svcs = $0
    }
    /^[[:space:]]*ports:/ {
      has_ports = 1
      sub(/^[[:space:]]*ports:[[:space:]]*/, "")
      ports = $0
    }
    END {
      gsub(/[[:space:]]+/, " ", svcs); sub(/^ /, "", svcs); sub(/ $/, "", svcs)
      gsub(/[[:space:]]+/, " ", ports); sub(/^ /, "", ports); sub(/ $/, "", ports)
      printf "%s\n%s\n%d\n", svcs, ports, (has_svcs && has_ports)
    }
  '
}

load_fwd_cache() {
  local out rt_svcs='' rt_ports='' pm_svcs='' pm_ports=''
  local -a parsed
  FWD_CACHE_VALID=0
  FWD_RT_SVCS='' FWD_RT_PORTS='' FWD_PM_SVCS='' FWD_PM_PORTS=''
  [[ $BACKEND == firewalld && -n $ZONE ]] || return 0
  if ((ACTIVE)); then
    out=$(LC_ALL=C firewall-cmd --zone="$ZONE" --list-all 2>/dev/null) || return 1
    mapfile -t parsed < <(parse_fwd_list_all <<<"$out")
    [[ ${parsed[2]:-} == 1 ]] || return 1
    rt_svcs=${parsed[0]:-}
    rt_ports=${parsed[1]:-}
    out=$(LC_ALL=C firewall-cmd --permanent --zone="$ZONE" --list-all 2>/dev/null) || return 1
    mapfile -t parsed < <(parse_fwd_list_all <<<"$out")
    [[ ${parsed[2]:-} == 1 ]] || return 1
    pm_svcs=${parsed[0]:-}
    pm_ports=${parsed[1]:-}
  else
    out=$(LC_ALL=C firewall-offline-cmd --zone="$ZONE" --list-all 2>/dev/null) || return 1
    mapfile -t parsed < <(parse_fwd_list_all <<<"$out")
    [[ ${parsed[2]:-} == 1 ]] || return 1
    pm_svcs=${parsed[0]:-}
    pm_ports=${parsed[1]:-}
  fi
  FWD_RT_SVCS=$rt_svcs
  FWD_RT_PORTS=$rt_ports
  FWD_PM_SVCS=$pm_svcs
  FWD_PM_PORTS=$pm_ports
  FWD_CACHE_VALID=1
}

fwd_allows_live() {
  local scope=$1 spec=$2 rc=0
  fwd_cmd "$scope" --query-port="$spec" >/dev/null 2>&1 || rc=$?
  ((rc == 1)) || return "$rc" # 0 已存在，1 不存在，其他值是查询出错
  [[ $spec == 22/tcp ]] && fwd_cmd "$scope" --query-service=ssh >/dev/null 2>&1
}

fwd_allows() {
  local scope=$1 spec=$2 ports='' svcs=''
  if ((FWD_CACHE_VALID)); then
    case $scope in
      runtime) ports=$FWD_RT_PORTS svcs=$FWD_RT_SVCS ;;
      permanent | offline) ports=$FWD_PM_PORTS svcs=$FWD_PM_SVCS ;;
      *) return 2 ;;
    esac
    if [[ " $ports " == *" $spec "* ]]; then return 0; fi
    if [[ $spec == 22/tcp && " $svcs " == *" ssh "* ]]; then return 0; fi
    if [[ $ports != *-* ]]; then return 1; fi
  fi
  fwd_allows_live "$scope" "$spec"
}

# 一次读取供本轮规划使用；写入后重新读取，供复查使用。
read_firewall() {
  local status added rc peer=${SSH_CONNECTION:-}
  ACTIVE=0
  if [[ $BACKEND == firewalld ]]; then
    if ((PROBE_VALID)); then
      ACTIVE=$PROBE_FWD_ACTIVE
      PROBE_VALID=0
      return 0
    fi
    if is_active firewalld; then ACTIVE=1; else
      rc=$?
      ((rc == 252)) || { log_error "无法确定 Firewalld 运行状态（${rc}）"; return 1; }
    fi
    return 0
  fi
  if ((PROBE_VALID)); then
    status=$PROBE_UFW_OUT
    PROBE_VALID=0
  else
    status=$(LC_ALL=C ufw status 2>/dev/null) || {
      log_error "无法读取 UFW 状态，请检查权限或运行 ufw status 排查"
      return 1
    }
  fi
  if [[ $status == 'Status: active'* ]]; then
    ACTIVE=1
    UFW_RULES=$(awk -v peer="${peer%% *}" '{
      sub(/[[:space:]]+#.*/, "")
      v6 = /\(v6\)/; gsub(/ \(v6\)/, "")
      for (i=2; i<=NF; i++) if ($i ~ /^(ALLOW|LIMIT|DENY|REJECT)$/) {
        if ($(i+1) == "OUT" || $(i+1) == "FWD") next
        target = $1
        if (i >= 3 && $2 != "on" && ($1 == "Anywhere" || $1 ~ /\./ || ($1 ~ /:/ && $1 !~ /^[0-9]+:[0-9]+(\/|$)/))) {
          target = $2
        }
        if (target == "Anywhere" || target ~ /^Anywhere\/(tcp|udp)$/ || target ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?(\/(tcp|udp))?$/ || (target ~ /:/ && target !~ /^[0-9]+:[0-9]+(\/|$)/)) {
          if (target ~ /\/(tcp|udp)$/) { sub(/.*\//, "", target); target = "any/" target }
          else target = "any"
        }
        if ($i == "DENY" || $i == "REJECT") { print "deny", target; break }
        s = i + 1
        if (s <= NF && $s == "IN") s++
        src = ""
        for (j = s; j <= NF; j++) src = src (src == "" ? "" : " ") $j
        if (i != 2 || src != "Anywhere" || v6 != (index(peer, ":") != 0)) print "scoped", target
        else print target
        break
      }
    }' <<<"$status") || return 1
  elif [[ $status == 'Status: inactive'* ]]; then
    added=$(LC_ALL=C ufw show added 2>/dev/null) || {
      log_error "无法读取 UFW 规则（ufw show added 失败），请检查权限或运行 ufw status 排查"
      return 1
    }
    UFW_RULES=$(awk '
      $1 == "ufw" && $2 ~ /^(allow|limit|deny|reject)$/ && $3 != "out" {
        sub(/ comment .*/, "")
        p = 3
        if ($p == "in") p++
        if ($p == "log" || $p == "log-all") p++
        if (NF == p) {print ($2 ~ /^(deny|reject)$/ ? "deny " : "") $p; next}
        target = ""; proto = ""
        for (i=p; i<NF; i++) {
          if ($i == "port" || $i == "app") target = $(i+1)
          else if ($i == "proto") proto = $(i+1)
        }
        if (target == "") target = "any"
        if (proto != "" && target !~ /\//) target = target "/" proto
        print ($2 ~ /^(deny|reject)$/ ? "deny" : "scoped"), target
      }' <<<"$added") || return 1
  else
    log_error "无法识别 UFW 的运行状态"; return 1
  fi
}

# allows 端口/协议：现有规则是否已放行。不限协议的规则也算；22/tcp 还认 OpenSSH 应用配置和 ssh 服务
allows() {
  local spec=$1 port=${1%/*} proto=${1#*/} is_ssh=0
  case $BACKEND in
    ufw)
      [[ $spec == 22/tcp ]] && is_ssh=1
      awk -v port="$port" -v proto="$proto" -v is_ssh="$is_ssh" '
        function match_target(target,    rule_proto, body, n, i, item, item_proto, items, bounds, a, b, p) {
          if (is_ssh && target == "OpenSSH") return 1
          rule_proto = ""
          body = target
          if (body ~ /\/(tcp|udp)$/) {
            rule_proto = body
            sub(/.*\//, "", rule_proto)
            sub(/\/(tcp|udp)$/, "", body)
          }
          if (body == "any" || body == "Anywhere") {
            return (rule_proto == "" || rule_proto == proto) ? 1 : 0
          }
          n = split(body, items, ",")
          for (i = 1; i <= n; i++) {
            item = items[i]
            item_proto = rule_proto
            if (item ~ /\/(tcp|udp)$/) {
              item_proto = item
              sub(/.*\//, "", item_proto)
              sub(/\/(tcp|udp)$/, "", item)
            }
            if (item_proto != "" && item_proto != proto) continue
            if (item ~ /^[0-9]+$/) {
              if ((item + 0) == (port + 0)) return 1
            } else if (item ~ /^[0-9]+:[0-9]+$/) {
              split(item, bounds, ":")
              a = bounds[1] + 0; b = bounds[2] + 0; p = port + 0
              if (a <= p && p <= b) return 1
            }
          }
          return 0
        }
        {
          if ($1 == "deny" && NF >= 2) {
            if (match_target($2)) has_deny = 1
          } else if ($1 == "scoped" && NF >= 2) {
            if (match_target($2)) has_scoped = 1
          } else if (NF == 1) {
            if (match_target($1)) has_allow = 1
          }
        }
        END {
          if (has_deny) exit 2
          if (has_allow) exit 0
          if (has_scoped) exit 2
          exit 1
        }
      ' <<<"$UFW_RULES"
      ;;
    firewalld)
      if ((ACTIVE)); then
        fwd_allows runtime "$spec" && fwd_allows permanent "$spec"
      else
        fwd_allows offline "$spec"
      fi
      ;;
    *) return 1 ;;
  esac
}

# 查询错误或已有定向规则时，不能自动新增一条面向所有地址的规则。
plan_allows() {
  local rc=0
  allows "$1" || rc=$?
  ((rc <= 1)) || die "无法确认 $1 对当前连接的放行策略，请检查已有规则"
  return "$rc"
}

# 对外监听的端口，每行「端口/协议 进程名」；排除回环和链路本地地址、DHCP 客户端、SSH 端口
exposed_ports() {
  command_exists ss || return 1
  ss -Hltunp 2>/dev/null | awk -v ssh="$PORT/tcp" '{
    proto = $1; addr = $5; port = addr
    sub(/.*:/, "", port); sub(/:[^:]*$/, "", addr)
    if (port !~ /^[0-9]+$/ || addr ~ /^(127\.|\[::1\]|::1$|\[fe80|fe80)/) next
    spec = port "/" proto
    if (spec == ssh || spec == "68/udp" || spec == "546/udp" || seen[spec]++) next
    name = "?"
    if (match($0, /\(\("[^"]+"/)) name = substr($0, RSTART + 3, RLENGTH - 4)
    print spec, name
  }' | sort -n
}

# ---------- 状态记录 ----------
load_state() {
  BACKEND='' ZONE='' S_ENABLED=0 S_RULES=''
  local key value
  local -a old
  if [[ -f $STATE ]]; then
    while IFS='=' read -r key value; do
      case $key in
        backend) BACKEND=$value ;;
        zone) ZONE=$value ;;
        enabled) S_ENABLED=$value ;;
        rules) S_RULES=$value ;;
      esac
    done <"$STATE"
  elif [[ -f $LEGACY_STATE ]]; then
    mapfile -t old <"$LEGACY_STATE"
    BACKEND=${old[0]:-} S_RULES=${old[1]:+${old[1]}/tcp} ZONE=${old[2]:-}
    [[ $ZONE == - ]] && ZONE=''
  else
    return 1
  fi
  [[ $BACKEND == ufw || $BACKEND == firewalld ]] && [[ $S_ENABLED == 0 || $S_ENABLED == 1 || $S_ENABLED == 2 ]]
}

save_state() {
  local tmp
  if ((S_ENABLED == 0)) && [[ -z $S_RULES ]]; then
    rm -f -- "$STATE" "$LEGACY_STATE" || { log_error "无法清理防火墙状态文件：$STATE"; return 1; }
    return 0
  fi
  install -d -m 700 "$STATE_DIR" || return 1
  tmp=$(mktemp "$STATE_DIR/.firewall.XXXXXX") || return 1
  if printf 'backend=%s\nzone=%s\nenabled=%s\nrules=%s\n' "$BACKEND" "$ZONE" "$S_ENABLED" "$S_RULES" >"$tmp" &&
    mv -f -- "$tmp" "$STATE"; then
    rm -f -- "$LEGACY_STATE" || { log_error "无法清理旧版防火墙状态文件：$LEGACY_STATE"; return 1; }
  else
    rm -f -- "$tmp"; return 1
  fi
}

# ---------- 修改 ----------
add_rule() {
  local spec=$1 scope record rc previous prev_active
  local -a scopes=(ufw)
  invalidate_cache
  if [[ $BACKEND == firewalld ]]; then
    if ((ACTIVE)); then scopes=(permanent runtime); else scopes=(offline); fi
  fi
  for scope in "${scopes[@]}"; do
    record=$spec rc=0
    if [[ $scope == ufw ]]; then
      prev_active=$ACTIVE
      read_firewall || { log_error "无法核对 $spec 的已有规则（${scope}）"; return 1; }
      if ((ACTIVE != prev_active)); then
        ACTIVE=$prev_active
        log_error "防火墙启用状态已变化，已中止操作"
        return 1
      fi
      allows "$spec" || rc=$?
    else
      fwd_allows_live "$scope" "$spec" || rc=$?
      [[ $scope == offline ]] || record="$spec@$scope"
    fi
    ((rc != 0)) || continue
    ((rc == 1)) || { log_error "无法核对 $spec 的已有规则（${scope}）"; return 1; }
    # 先记录已确认缺少的规则。命令部分生效或进程中断后，--undo 仍能逐条核对。
    if [[ " $S_RULES " != *" $record "* ]]; then
      previous=$S_RULES
      S_RULES+="${S_RULES:+ }$record"
      save_state || { S_RULES=$previous; return 1; }
    fi
    RUN_RULES+=("$record")
    invalidate_cache
    if [[ $scope == ufw ]]; then
      run_task "放行 $spec" ufw allow "$spec" || return 1
    else
      run_task "放行 ${spec}（${scope}）" fwd_cmd "$scope" --add-port="$spec" || return 1
    fi
  done
}

delete_rule() {
  local spec=${1%@*} scope rc added
  local -a scopes=(permanent runtime) # 无后缀是旧记录，或启动前写入的规则
  invalidate_cache
  if [[ $BACKEND == ufw ]]; then
    added=$(LC_ALL=C ufw show added) || return 1
    if grep -qxF "ufw allow $spec" <<<"$added"; then
      ufw --force delete allow "$spec" || return 1
    fi
    return 0
  fi
  if [[ $1 == *@* ]]; then scopes=("${1##*@}"); fi
  if ((!ACTIVE)); then
    [[ $1 != *@runtime ]] || return 0 # 服务停止时运行时规则已经消失
    scopes=(offline)
  fi
  for scope in "${scopes[@]}"; do
    rc=0; fwd_cmd "$scope" --query-port="$spec" >/dev/null || rc=$?
    ((rc != 1)) || continue
    ((rc == 0)) || return 1
    fwd_cmd "$scope" --remove-port="$spec" || return 1
  done
}

enable_backend() {
  invalidate_cache
  case $BACKEND in
    ufw) ufw --force enable ;;
    firewalld)
      if ((RUN_ENABLED == 2)); then systemctl start firewalld; else systemctl enable --now firewalld; fi ;;
  esac
}

disable_backend() {
  invalidate_cache
  case $BACKEND in
    ufw) ufw --force disable ;;
    firewalld)
      if (($1 == 2)); then systemctl stop firewalld; else systemctl disable --now firewalld; fi ;;
  esac
}

hint_enable_failure() {
  local start_line=${1:-0}
  [[ -r $VPS_INIT_LOG ]] || return 0
  if tail -n +"$((start_line + 1))" "$VPS_INIT_LOG" 2>/dev/null |
    grep -Eq 'Permission denied|Operation not permitted|ip_tables|nf_tables|Could not load logging rules'; then
    log_warn "检测到内核或权限受限（常见于 OpenVZ / LXC 等容器，宿主机未开放 netfilter/iptables）"
    ui_hint "此环境通常无法启用本机防火墙，请改用云服务商控制台的安全组规则"
  fi
}

# revert 是否关闭防火墙 规则…：撤销指定的修改，并同步更新状态记录
revert() {
  local disable=$1 rule kept item failed=0
  local -a recorded
  shift
  invalidate_cache
  if ((disable)); then
    run_task "关闭 $(backend_name "$BACKEND")" disable_backend "$disable" ||
      { log_error "关闭防火墙失败，已保留放行规则和撤销记录"; return 1; }
    S_ENABLED=0
    save_state || return 1
  fi
  if [[ $BACKEND == firewalld ]]; then read_firewall || return 1; fi
  for rule in "$@"; do
    if ! run_task "删除规则 $rule" delete_rule "$rule"; then failed=1; continue; fi
    kept=''
    # 中断 read 时，退出处理函数可能继承空的 IFS。按记录格式显式拆分。
    IFS=' ' read -r -a recorded <<<"$S_RULES"
    for item in ${recorded[@]+"${recorded[@]}"}; do
      [[ $item == "$rule" ]] || kept+="${kept:+ }$item"
    done
    S_RULES=$kept
    save_state || return 1
  done
  ((failed == 0)) || { log_error "部分规则未删除，已保留记录，请重试 --undo"; return 1; }
}

rollback_firewall() {
  ZONE=$RULE_ZONE
  revert "$RUN_ENABLED" ${RUN_RULES[@]+"${RUN_RULES[@]}"} || return 1
  log_warn "已撤销本次修改。请检查云服务商安全组和 SSH 端口 $PORT"
}

port_spec() {
  local port proto=tcp
  case $1 in
    */tcp | */udp) proto=${1##*/} ;;
    */*) return 1 ;;
  esac
  port=$(port_number "${1%/*}") || return 1
  printf '%s/%s\n' "$port" "$proto"
}

scan_listening_ports() {
  local spec name rc listening
  SCAN_BLOCKED=() SCAN_NAMES=() SCAN_DOCKER=() SCAN_PODMAN=() SCAN_SCOPED=()
  listening=$(exposed_ports) || return 1
  while read -r spec name; do
    [[ -n $spec ]] || continue
    rc=0; allows "$spec" || rc=$?
    ((rc != 0)) || continue
    if ((rc != 1)); then
      SCAN_SCOPED+=("$spec")
      continue
    fi
    case $name in
      docker-proxy) SCAN_DOCKER+=("$spec") ;;
      podman | rootlessport | pasta | slirp4netns) SCAN_PODMAN+=("$spec") ;;
      *) SCAN_BLOCKED+=("$spec") SCAN_NAMES+=("$name") ;;
    esac
  done <<<"$listening"
}

print_listening_ports() {
  local i spec heading=${1:-启用后，下列监听端口可能无法从外部访问：}
  for spec in ${SCAN_SCOPED[@]+"${SCAN_SCOPED[@]}"}; do
    log_info "$spec 的现有策略需单独核对"
  done
  if ((${#SCAN_BLOCKED[@]})); then
    printf '\n'
    log_warn "$heading"
    for i in "${!SCAN_BLOCKED[@]}"; do
      printf '      %s%s%s%s\n' "$(ui_pad "${SCAN_BLOCKED[i]}" 12)" "$C_DIM" "${SCAN_NAMES[i]}" "$C_RESET"
    done
  fi
  if ((${#SCAN_DOCKER[@]})); then
    log_info "Docker 映射的端口（${SCAN_DOCKER[*]}）通常绕过本机防火墙，不受影响"
  fi
  if ((${#SCAN_PODMAN[@]})); then
    log_info "Podman / 容器代理端口（${SCAN_PODMAN[*]}）：rootful 映射通常绕过本机防火墙，rootless 需视网络模式决定是否放行"
  fi
}

# 列出启用后会被挡住的服务，让用户选择一并放行的端口，结果追加到 RULES
choose_extra_ports() {
  local spec input token normalized found
  local -a picked tokens
  if ! scan_listening_ports; then
    log_warn "无法用 ss 列出监听端口。请先核对业务端口，必要时用 --allow 指定放行清单"
    return 0
  fi
  print_listening_ports "启用后，下列监听端口可能无法从外部访问："
  (($# == 0)) || return 0 # 调用者已给出清单，仍展示监听情况
  ((${#SCAN_BLOCKED[@]})) || return 0
  while :; do
    input=$(ask "要一并放行哪些？输入端口（空格分隔），a = 全部，直接回车 = 都不放行：")
    read -ra tokens <<<"${input//$'\n'/ }"
    picked=()
    for token in ${tokens[@]+"${tokens[@]}"}; do
      if [[ $token == a || $token == all ]]; then
        picked+=("${SCAN_BLOCKED[@]}")
      elif normalized=$(port_spec "$token"); then
        found=0
        for spec in "${SCAN_BLOCKED[@]}"; do
          if [[ $spec == "$normalized" || ($token != */* && ${spec%/*} == "${normalized%/*}") ]]; then
            picked+=("$spec")
            found=1
          fi
        done
        ((found)) || picked+=("$normalized")
      else
        log_error "看不懂「${token}」，请输入端口号，例如 3000 或 51413/udp"
        continue 2
      fi
    done
    RULES+=(${picked[@]+"${picked[@]}"})
    return 0
  done
}

# ---------- 预览与主流程 ----------
preview() {
  local rule ssh_rc=0 ssh_ok=0 state_text ssh_text rc needs_manual=0
  for rule in "$@"; do
    rule=$(port_spec "$rule") || die "无效端口，请使用 1–65535 和 tcp 或 udp"
    RULES+=("$rule")
  done
  ui_title "防火墙预览（只读）" "仅读取本机防火墙与监听端口，不做任何修改"

  detect_backend
  if [[ $BACKEND == none ]]; then
    log_warn "没有安装 UFW 或 Firewalld；本工具不会擅自安装防火墙"
    log_info "如需安装：Debian/Ubuntu 用 apt install ufw，RHEL 系用 dnf install firewalld，装好后重新运行"
    return 0
  fi

  if ! is_root; then
    ui_section "基础信息"
    ui_kv "防火墙" "$(backend_name "$BACKEND")"
    if PORT=$(detect_ssh_port 2>/dev/null); then
      ui_kv "SSH 端口" "$PORT/tcp"
    else
      ui_kv "SSH 端口" "未唯一确定（非 root 可能无法读取 sshd -T）"
    fi
    printf '\n'
    ui_hint "读取防火墙规则详情与监听进程需要 root 权限"
    return 0
  fi

  PORT=$(detect_ssh_port 2>/dev/null || true)
  read_firewall || die "无法读取防火墙状态，已停止"
  if [[ $BACKEND == firewalld ]]; then
    if ((!ACTIVE)) && ! command_exists firewall-offline-cmd; then
      ui_kv "防火墙" "Firewalld · $(ui_bad 未启用)"
      log_warn "Firewalld 未运行且缺少 firewall-offline-cmd，无法先放行 SSH 再启动"
      return 0
    fi
    ZONE=$(fwd_zone)
    load_fwd_cache || true
  fi

  if ((ACTIVE)); then state_text=$(ui_good 已启用); else state_text=$(ui_bad 未启用); fi
  ui_section "当前状态"
  ui_kv "防火墙" "$(backend_name "$BACKEND") · $state_text${ZONE:+ · 区域 $ZONE}"

  if [[ -z $PORT ]]; then
    ui_kv "SSH 端口" "$(ui_bad 无法唯一确定)"
    log_warn "无法确定 SSH 端口；为避免把自己锁在外面，无法自动生成方案"
    return 0
  fi

  allows "$PORT/tcp" || ssh_rc=$?
  if ((ssh_rc == 0)); then
    ssh_ok=1
    ssh_text=$(ui_good 已放行)
  elif ((ssh_rc == 1)); then
    ssh_text=$(ui_bad 未放行)
  else
    ssh_text=$(ui_bad 需核对已有规则)
    needs_manual=1
  fi
  ui_kv "SSH 端口" "$PORT/tcp · $ssh_text"

  if scan_listening_ports; then
    print_listening_ports "当前未放行的对外监听端口："
  else
    log_warn "无法用 ss 列出监听端口"
  fi

  local -A seen=()
  local -a todo=()
  for rule in "$PORT/tcp" ${RULES[@]+"${RULES[@]}"}; do
    [[ -z ${seen[$rule]:-} ]] || continue
    seen[$rule]=1
    if [[ $rule == "$PORT/tcp" ]]; then
      ((ssh_ok)) && continue
      ((ssh_rc == 1)) && todo+=("$rule")
    else
      rc=0; allows "$rule" || rc=$?
      if ((rc == 1)); then todo+=("$rule")
      elif ((rc > 1)); then
        log_warn "$rule 的现有放行策略需人工核对"
        needs_manual=1
      fi
    fi
  done

  ui_section "计划动作"
  if ((needs_manual)); then
    log_warn "存在需人工核对的规则，请先检查已有防火墙策略"
  elif ((ACTIVE && ${#todo[@]} == 0)); then
    log_ok "防火墙已启用，请求的端口已放行，无需修改"
  else
    for rule in ${todo[@]+"${todo[@]}"}; do log_info "• 放行 $rule"; done
    ((ACTIVE)) || log_info "• 启用 $(backend_name "$BACKEND")，其他端口按已有规则和默认策略处理"
    if ((!ACTIVE && $# == 0 && ${#SCAN_BLOCKED[@]} > 0)); then
      ui_hint "运行交互模式时可选择是否一并放行上述监听端口"
    fi
  fi
}

check() {
  local ssh_ok=0 rule state_text ssh_text log_lines=0 test_ip test_cmd
  for rule in "$@"; do
    rule=$(port_spec "$rule") || die "无效端口，请使用 1–65535 和 tcp 或 udp"
    RULES+=("$rule")
  done
  require_root
  lock_module firewall
  ui_title "防火墙" "确保 SSH 端口已放行，再启用防火墙。只在需要修改时才会询问。"

  ui_step 1 3 "检查现状"
  PORT=$(detect_ssh_port) || die "无法确定 SSH 端口；为避免把自己锁在外面，已停止"
  detect_backend
  if [[ $BACKEND == none ]]; then
    log_warn "没有安装 UFW 或 Firewalld；本工具不会擅自安装防火墙"
    log_info "如需安装：Debian/Ubuntu 用 apt install ufw，RHEL 系用 dnf install firewalld，装好后重新运行"
    (($# == 0)); return $?
  fi
  read_firewall || die "无法读取防火墙状态，已停止"
  if [[ $BACKEND == firewalld ]]; then
    ((ACTIVE)) || command_exists firewall-offline-cmd ||
      die "Firewalld 未运行且缺少 firewall-offline-cmd，无法先放行 SSH 再启动，已停止"
    ZONE=$(fwd_zone)
    load_fwd_cache || true
  fi

  plan_allows "$PORT/tcp" && ssh_ok=1
  if ((ACTIVE)); then state_text=$(ui_good 已启用); else state_text=$(ui_bad 未启用); fi
  if ((ssh_ok)); then ssh_text=$(ui_good 已放行); else ssh_text=$(ui_bad 未放行); fi
  ui_kv "防火墙" "$(backend_name "$BACKEND") · $state_text${ZONE:+ · 区域 $ZONE}"
  ui_kv "SSH 端口" "$PORT/tcp · $ssh_text"
  RULES=("$PORT/tcp" ${RULES[@]+"${RULES[@]}"})
  if ((!ACTIVE)); then
    choose_extra_ports "$@"
  fi

  # 去重，并去掉已经放行的端口：已有规则不算本工具添加的，撤销时也就不会误删
  local -A seen=()
  local -a requested=() todo=()
  for rule in ${RULES[@]+"${RULES[@]}"}; do
    [[ -z ${seen[$rule]:-} ]] || continue
    seen[$rule]=1
    requested+=("$rule")
    if [[ $rule == "$PORT/tcp" ]]; then
      ((ssh_ok)) && continue
    elif plan_allows "$rule"; then continue; fi
    todo+=("$rule")
  done
  if ((ACTIVE && ${#todo[@]} == 0)); then
    log_ok "防火墙已启用，请求的端口已放行，无需修改"; return 0
  fi
  has_tty || die "防火墙修改需要交互终端，以便确认端口和验证新连接"
  local planned_backend=$BACKEND was_active=$ACTIVE
  RULE_ZONE=$ZONE
  if [[ -f $STATE || -f $LEGACY_STATE ]]; then
    load_state || die "无法读取已有防火墙记录：$STATE_DIR"
    [[ $BACKEND == "$planned_backend" && $ZONE == "$RULE_ZONE" ]] ||
      die "已有记录属于其他防火墙或区域，请先检查 $STATE_DIR"
  fi

  ui_step 2 3 "确认方案"
  log_info "即将执行："
  for rule in ${todo[@]+"${todo[@]}"}; do log_info "• 放行 $rule"; done
  ((ACTIVE)) || log_info "• 启用 $(backend_name "$BACKEND")，其他端口按已有规则和默认策略处理"
  log_info "• 云服务商的安全组不受影响，需要时请在服务商控制台另行放行"
  confirm "确认执行？" || { log_info "已取消，防火墙没有任何修改"; return 0; }

  # 等待确认期间，其他管理工具可能已调整规则、启动服务或切换区域。
  detect_backend
  if [[ $BACKEND != "$planned_backend" ]] || ! read_firewall; then
    die "防火墙状态已经变化或无法读取，请重新运行"
  fi
  if ((ACTIVE != was_active)) || { [[ $BACKEND == firewalld ]] && [[ $(fwd_zone) != "$RULE_ZONE" ]]; }; then
    die "防火墙状态或区域已经变化，请重新运行"
  fi
  if [[ $BACKEND == firewalld ]]; then
    load_fwd_cache || true
  fi
  # 原本放行的端口可能已被别人关闭，不能按过期的清单启用防火墙。
  for rule in "${requested[@]}"; do
    if [[ " ${todo[*]-} " != *" $rule "* ]] && ! plan_allows "$rule"; then
      die "$rule 的放行策略已经变化，请重新运行"
    fi
  done

  ui_step 3 3 "应用并验证"
  guard_changes rollback_firewall
  for rule in ${todo[@]+"${todo[@]}"}; do
    add_rule "$rule" || die "放行 $rule 失败"
  done
  if ((!was_active)); then
    RUN_ENABLED=1
    if [[ $BACKEND == firewalld ]] && systemctl is-enabled --quiet firewalld; then RUN_ENABLED=2; fi
    S_ENABLED=$RUN_ENABLED
    save_state # 先记录再启用：即使中途断开，也能用 --undo 撤销
    [[ -r $VPS_INIT_LOG ]] && log_lines=$(wc -l <"$VPS_INIT_LOG" 2>/dev/null || echo 0)
    if ! run_task "启用 $(backend_name "$BACKEND")" enable_backend; then
      invalidate_cache
      hint_enable_failure "$log_lines"
      die "启用防火墙失败"
    fi
    invalidate_cache
  fi
  # 启用后重新检查。Firewalld 刚启动时，SSH 网卡可能属于默认区域以外的区域，要按实际区域检查
  local verified=1
  if ! read_firewall || ((!ACTIVE)); then
    verified=0
  elif [[ $BACKEND == firewalld ]] && ! ZONE=$(fwd_zone); then
    verified=0
  else
    [[ $BACKEND != firewalld ]] || load_fwd_cache || true
    for rule in "${requested[@]}"; do
      if ! allows "$rule"; then verified=0; break; fi
    done
  fi
  ((verified)) || die "应用后端口检查未通过"
  ZONE=$RULE_ZONE

  test_ip=$(detect_primary_ip)
  test_ip=${test_ip:-<服务器IP>}
  if [[ $PORT != 22 ]]; then
    test_cmd="ssh -p ${PORT} root@${test_ip}"
  else
    test_cmd="ssh root@${test_ip}"
  fi
  printf '\n'
  log_info "测试命令参考：${test_cmd}"
  verify_connection "新窗口能连上吗？" || return 0
  commit_changes
  log_ok "完成。如需撤销：$(cmd_hint firewall --undo)"
}

undo() {
  require_root
  lock_module firewall
  if [[ ! -f $STATE && ! -f $LEGACY_STATE ]]; then log_info "没有本工具做过的防火墙修改，无需撤销"; return 0; fi
  load_state || die "无法读取已有防火墙记录：$STATE_DIR"
  local rule port
  local -a rules_arr=()
  IFS=' ' read -r -a rules_arr <<<"$S_RULES"
  ui_title "撤销防火墙修改"
  for rule in ${rules_arr[@]+"${rules_arr[@]}"}; do log_info "• 删除规则 $rule"; done
  if ((S_ENABLED)); then
    log_info "• 关闭 $(backend_name "$BACKEND")（它是本工具启用的）"
  elif is_active "$BACKEND" && port=$(detect_ssh_port) && [[ " $S_RULES " == *" $port/tcp "* || " $S_RULES " == *" $port/tcp@"* ]]; then
    log_warn "防火墙会继续运行，而 SSH 端口 $port 的放行规则将被删除；如果没有其他规则放行它，新的 SSH 连接会被拒绝"
  fi
  has_tty || die "撤销防火墙修改需要交互终端"
  confirm "确认撤销？" || { log_info "已取消"; return 0; }
  revert "$S_ENABLED" ${rules_arr[@]+"${rules_arr[@]}"}
  log_ok "已撤销本工具的防火墙修改"
}

summary() {
  is_root || { echo '需要 root'; return 0; }
  detect_backend
  [[ $BACKEND != none ]] || { ui_bad '未安装 UFW / Firewalld'; echo; return 0; }
  read_firewall 2>/dev/null || { printf '%s · %s\n' "$(backend_name "$BACKEND")" "$(ui_bad 状态读取失败)"; return 0; }
  if ((!ACTIVE)); then
    printf '%s · %s\n' "$(backend_name "$BACKEND")" "$(ui_bad 未启用)"
    return 0
  fi
  if [[ $BACKEND == firewalld ]]; then
    ZONE=$(fwd_zone)
    load_fwd_cache || true
  fi
  printf '%s · %s' "$(backend_name "$BACKEND")" "$(ui_good 已启用)"
  if PORT=$(detect_ssh_port); then
    if allows "$PORT/tcp"; then printf ' · SSH %s/tcp 已放行' "$PORT"
    elif (($? == 1)); then printf ' · %s' "$(ui_bad "SSH $PORT/tcp 未放行")"
    else printf ' · %s' "$(ui_bad "SSH $PORT/tcp 需核对已有规则")"; fi
  fi
  echo
}

status() {
  ui_title "防火墙"
  is_root || { log_info "需要 root 才能读取防火墙状态"; return 0; }
  ui_kv "状态" "$(summary)"
  if load_state; then
    local note=${S_RULES:-无规则}
    if ((S_ENABLED)); then note+='；防火墙由本工具启用'; fi
    ui_kv "本工具修改" "$note"
  fi
}

main() {
  case ${1:-check} in
    --check | --dry-run | preview)
      shift
      if (($#)); then
        [[ $1 == --allow ]] || die "用法：firewall.sh --check [--allow 端口…]"
        shift
        (($#)) || die "--allow 后需要至少一个端口"
      fi
      preview "$@"
      ;;
    --allow)
      shift
      (($#)) || die "--allow 后需要至少一个端口"
      check "$@"
      ;;
    check | firewall | menu)
      (($# <= 1)) || die "参数过多：指定放行端口请使用 --allow"
      check
      ;;
    status) (($# <= 1)) || die "参数过多"; status ;;
    summary) (($# <= 1)) || die "参数过多"; summary ;;
    --undo | undo) (($# <= 1)) || die "参数过多"; undo ;;
    -h | --help) usage ;;
    *) log_error "未知命令：$1"; usage >&2; exit 2 ;;
  esac
}

main "$@"
