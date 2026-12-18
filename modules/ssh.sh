#!/usr/bin/env bash
# SSH 密钥登录：为 root 安装公钥并关闭密码登录。支持交互向导、命令参数、只读预览和撤销。
set -Eeuo pipefail
MODULE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
source "$MODULE_DIR/../lib/common.sh"

DROP=/etc/ssh/sshd_config.d/00-key-only.conf
ROOT_HOME=~root
AUTH=$ROOT_HOME/.ssh/authorized_keys
SIGNATURE='由 ssh-key-only.sh 生成' # 本工具写入的配置都带这句，用来识别
# 状态文件格式与 0.3.x 保持一致，旧版本留下的记录可以直接撤销
STATE=/var/lib/vps-init/ssh
BACKUP=$STATE/00-key-only.conf.backup
MARKER=$STATE/original-existed
KEYS=()
KEY_FPS=()
KEY_LINES=()
before=''
HAD_STATE=0
DROP_WRITTEN=0

usage() {
  cat <<EOF
用法：ssh.sh [参数]

  （无参数）          交互向导
  'ssh-ed25519 AAAA…' 直接添加这把公钥（多行即多把）
  gh:<用户名>         导入 github.com/<用户名>.keys 上的全部公钥
  https://…           从网址获取公钥
  --use-existing      使用 root 已有的公钥关闭密码登录，无需交互
  --check             预览本机 SSH 状态与就绪情况（只读，不修改配置）
  --undo              撤销：恢复原来的登录方式（已添加的公钥保留）
  status              查看 SSH 登录状态
EOF
}

# ---------- 公钥 ----------
fingerprint() { ssh-keygen -lf - <<<"$1" 2>/dev/null | awk '{print $2}'; }
list_auth() { if [[ -f $AUTH ]]; then ssh-keygen -lf "$AUTH" 2>/dev/null || true; fi; }

# 云镜像可能给 root 预置了带 command= 的跳转密钥。能读到指纹不代表能登录。
has_login_key() {
  [[ -s $AUTH ]] && awk '$1 ~ /^(ssh-|ecdsa-|sk-)/ {print}' "$AUTH" | ssh-keygen -lf - >/dev/null 2>&1
}

# 把 ssh-keygen -l 的输出排成「类型  指纹  备注」
print_keys() {
  awk '{
    type = $NF; gsub(/[()]/, "", type); note = ""
    for (i = 3; i < NF; i++) note = note (i > 3 ? " " : "") $i
    if (note == "no comment") note = "（无备注）"
    printf "      %-8s %s  %s\n", type, $2, note
  }'
}

fetch_url() {
  local url=$1
  local -a curl_opts=(-q --proto '=https' -gfsSL --connect-timeout 8 --max-time 20 --max-filesize 262144 --retry 2 --retry-delay 1)
  if command_exists curl; then
    curl "${curl_opts[@]}" "$url"
  elif command_exists wget; then
    wget --max-redirect=0 -qO- -T 30 -t 3 "$url"
  else
    log_error "未找到 curl 或 wget，无法从网络获取公钥"
    return 1
  fi
}

fetch() {
  local user body
  case $1 in
    gh:*)
      user=${1#gh:}
      [[ $user =~ ^[A-Za-z0-9-]+$ ]] || return 1
      body=$(fetch_url "https://github.com/${user}.keys") || return 1
      if [[ -z ${body//[[:space:]]/} ]]; then
        log_error "该 GitHub 账号（${user}）下没有公开的 SSH 公钥"
        return 2
      fi
      printf '%s\n' "$body"
      ;;
    https://*) fetch_url "$1" ;;
    http://*) log_error "为避免公钥在传输中被篡改，网址必须使用 HTTPS"; return 1 ;;
    *) printf '%s\n' "$1" ;;
  esac
}

# 校验一段文本里的公钥：每行只调用一次 ssh-keygen，同时缓存指纹和展示行
add_keys() {
  local line type blob info fp
  local -a new=() new_fps=() new_lines=()
  if [[ $1 == *"PRIVATE KEY"* ]]; then
    log_error "这是私钥！私钥只能留在你自己的设备上，这里需要的是公钥（ssh-ed25519 或 ssh-rsa 开头的一行）"
    return 1
  fi
  while IFS= read -r line; do
    line=${line%$'\r'}
    [[ -z ${line//[[:space:]]/} || $line == \#* ]] && continue
    read -r type blob _ <<<"$line"
    [[ $type =~ ^(ssh-|ecdsa-|sk-) ]] || { log_error "请粘贴不含额外选项的 SSH 公钥"; return 1; }
    info=$(ssh-keygen -lf - <<<"$line" 2>/dev/null || true)
    fp=$(awk 'NR == 1 {print $2}' <<<"$info")
    [[ -n $fp ]] || { log_error "无效公钥：$type ${blob:0:16}…"; return 1; }
    new+=("$line")
    new_fps+=("$fp")
    new_lines+=("$info")
  done <<<"$1"
  ((${#new[@]})) || { log_error "没有找到公钥"; return 1; }
  KEYS+=("${new[@]}")
  KEY_FPS+=("${new_fps[@]}")
  KEY_LINES+=("${new_lines[@]}")
  printf '%s\n' "${new_lines[@]}" | print_keys
}

# ---------- sshd ----------
sshd_version() { { ssh -V || sshd -V; } 2>&1 | grep -oE 'OpenSSH_[0-9.]+(p[0-9]+)?' | head -n 1 | tr _ ' ' || true; }

check_auth_path() {
  [[ ! -L $ROOT_HOME/.ssh && ! -L $AUTH && (! -e $AUTH || -f $AUTH) ]] ||
    die "公钥路径包含符号链接或不是普通文件，请先人工核对"
}

precheck() {
  command_exists sshd || die "没有找到 sshd，请先安装 openssh-server"
  command_exists ssh-keygen || die "没有找到 ssh-keygen，无法校验公钥"
  check_drop_owner
  check_auth_path
  # Debian/Ubuntu 的 sshd 在服务未运行时（例如从 VNC 控制台操作）缺这个目录会导致 sshd -t 报错
  [[ -d /run/sshd || ! -f /etc/debian_version ]] || install -d -m 755 /run/sshd
  grep -Eiq '^[[:space:]]*Include[[:space:]].*sshd_config\.d' /etc/ssh/sshd_config ||
    die "sshd_config 没有启用 sshd_config.d（OpenSSH 8.2 以下的老系统）；本工具不会直接修改主配置"
  sshd -t || die "当前 SSH 配置本身有错误（sshd -t 未通过），请先修复"
}

reload_sshd() {
  sshd -t || return 1
  if command_exists systemctl && systemctl --version >/dev/null 2>&1; then
    # try-reload-or-restart：服务在运行就重载，没运行（如按需启动的 ssh.socket）就什么都不做
    systemctl try-reload-or-restart ssh 2>/dev/null || systemctl try-reload-or-restart sshd 2>/dev/null
  elif command_exists rc-service; then
    rc-service sshd reload
  elif command_exists service; then
    service ssh reload 2>/dev/null || service sshd reload
  else
    log_error "未找到服务管理命令，无法重载 sshd"
    return 1
  fi
}

# ---------- 备份与恢复 ----------
check_drop_owner() {
  if [[ -e $DROP || -L $DROP ]]; then
    if [[ -L $DROP || ! -f $DROP ]] || ! grep -Fq "$SIGNATURE" "$DROP"; then
      log_error "$DROP 不属于本工具；已停止，请检查该文件"
      if [[ -L $DROP ]]; then
        ui_hint "该路径是符号链接，可先运行 ls -l $DROP 核对目标后再处理"
      else
        ui_hint "可先运行 cat $DROP 查看内容，确认无需保留后备份或删除再重试"
      fi
      exit 1
    fi
  fi
}

save_original() {
  install -d -m 700 "$STATE"
  [[ -f $STATE/managed ]] && return 0
  if [[ -e $DROP ]]; then
    install -m 600 "$DROP" "$BACKUP"
    stat -c '%a' "$DROP" >"$STATE/original-mode"
    echo yes >"$MARKER"
  else
    echo no >"$MARKER"
  fi
  echo vps-init-ssh >"$STATE/managed"
}

restore_original() {
  local original mode=600 tmp
  original=$(cat "$MARKER") || return 1
  if [[ $original == yes ]]; then
    [[ -f $BACKUP ]] || { log_error "找不到原配置备份：$BACKUP"; return 1; }
    [[ -f $STATE/original-mode ]] && read -r mode <"$STATE/original-mode"
    tmp=$(mktemp "${DROP%/*}/.vps-init.XXXXXX") || return 1
    if ! { install -m "$mode" "$BACKUP" "$tmp" && mv -f -- "$tmp" "$DROP"; }; then rm -f "$tmp"; return 1; fi
  elif [[ $original == no ]]; then
    rm -f "$DROP"
  else
    log_error "原配置记录不完整：$MARKER"; return 1
  fi
}

# 回滚只撤销本次运行的改动：仅在已写入配置时恢复 DROP 并重载；状态目录是本次创建的才删除
restore_before_run() {
  if ((DROP_WRITTEN)); then
    check_drop_owner
    if [[ -f $before/drop ]]; then
      mv -f -- "$before/drop" "$DROP" || return 1
    else
      rm -f -- "$DROP" || return 1
    fi
    reload_sshd || return 1
  fi
  ((HAD_STATE)) || rm -rf -- "$STATE"
  [[ -z ${before:-} ]] || rm -rf -- "$before"
}

rollback_ssh() {
  restore_before_run || return 1
  log_warn "已恢复本次运行前的 SSH 配置（已添加的公钥保留）"
}

commit_ssh() {
  commit_changes
  [[ -z ${before:-} ]] || rm -rf -- "$before"
}

# 有登录 shell、却没有配置公钥的普通用户：关闭密码登录后他们将无法通过 SSH 登录
password_users_list() {
  local user home users=''
  while IFS=: read -r user home; do
    [[ -s $home/.ssh/authorized_keys ]] || users+="${users:+、}$user"
  done < <(awk -F: '$3 >= 1000 && $3 < 60000 && $7 !~ /(nologin|false|sync)$/ {print $1 ":" $6}' /etc/passwd)
  printf '%s' "$users"
}

warn_password_users() {
  local users
  users=$(password_users_list)
  [[ -z $users ]] || log_warn "这些用户还没有配置公钥，之后将无法用密码通过 SSH 登录：$users"
}

undo() {
  if [[ -f $STATE/managed ]]; then
    check_drop_owner
    restore_original || die "恢复原 SSH 配置失败"
  elif [[ -f $DROP ]] && grep -q "$SIGNATURE" "$DROP"; then
    rm -f "$DROP" # 早期版本只写这一个文件，没有状态目录
  else
    log_info "没有本工具的 SSH 配置，无需撤销"
    return 0
  fi
  reload_sshd || die "配置已恢复，但重载 sshd 失败；请保持当前连接并检查 sshd 状态"
  rm -rf "$STATE"
  log_ok "已撤销：SSH 恢复为原来的登录方式（已添加的公钥保留）"
}

# ---------- 应用 ----------
# sshd -T 在不同版本上可能输出 Port 或 port；只统一指令名，保留路径等值的大小写。
sshd_config_for() {
  sshd -T -C "$1" | awk '{$1=tolower($1); print}'
}

root_effective_config() {
  local peer addr port context effective hostname
  read -r peer _ addr port <<<"${SSH_CONNECTION:-}"
  peer=${peer:-127.0.0.1}
  context="user=root,addr=$peer"
  if [[ -n $addr && -n $port ]]; then context+=",laddr=$addr,lport=$port"; fi
  effective=$(sshd_config_for "$context,host=$peer") || return 1
  # UseDNS 开启时，Match Host 使用正向地址也匹配的客户端反查名。
  if [[ -n $addr ]] && grep -qx 'usedns yes' <<<"$effective"; then
    command_exists getent || { log_error "UseDNS 已开启，缺少 getent，无法校验客户端主机名"; return 1; }
    hostname=$(getent hosts "$peer" | awk 'NR == 1 {print tolower($2)}') || hostname=''
    if [[ -n $hostname ]] && getent ahosts "$hostname" | awk -v ip="$peer" '$1 == ip {ok=1} END {exit !ok}'; then
      sshd_config_for "$context,host=$hostname"
      return $?
    fi
  fi
  printf '%s\n' "$effective"
}

# AuthorizedKeysFile 可能列出多个路径；相对路径以 root 家目录为基准。
uses_auth_file() {
  local file
  local -a files
  read -ra files <<<"$(awk '$1 == "authorizedkeysfile" {$1=""; print}' <<<"$1")"
  for file in ${files[@]+"${files[@]}"}; do
    [[ $file != none ]] || continue
    file=${file//%%/$'\001'}
    file=${file//%h/$ROOT_HOME}
    file=${file//%u/root}
    file=${file//%U/0}
    file=${file//$'\001'/%}
    [[ $file == /* ]] || file=$ROOT_HOME/$file
    [[ $file -ef $AUTH ]] && return 0
  done
  return 1
}

apply() {
  local key fp have tmp effective setting i

  # 1. 安装公钥：按指纹去重，备注不同也不会重复添加
  check_drop_owner
  check_auth_path
  if ((${#KEYS[@]} == 0)) && ! has_login_key; then
    die "root 没有不带限制选项的有效公钥，不能自动关闭密码登录"
  fi
  install -d -m 700 "$ROOT_HOME/.ssh"
  [[ -f $AUTH ]] || touch "$AUTH"
  chmod 600 "$AUTH"
  have=$(list_auth | awk '{print $2}')
  if ((${#KEYS[@]})); then
    for i in "${!KEYS[@]}"; do
      key=${KEYS[i]}
      fp=${KEY_FPS[i]:-$(fingerprint "$key")}
      grep -qxF "$fp" <<<"$have" && continue
      [[ ! -s $AUTH || -z $(tail -c 1 "$AUTH") ]] || printf '\n' >>"$AUTH"
      printf '%s\n' "$key" >>"$AUTH"
      have+=$'\n'$fp
    done
  fi
  if command_exists restorecon; then restorecon -R "$ROOT_HOME/.ssh" || true; fi
  has_login_key || die "未找到不带限制选项的有效公钥，已保留公钥和原登录方式"

  # 2. 写入配置：先注册回滚保护与运行前快照，再写临时文件、原子替换
  install -d -m 755 "${DROP%/*}"
  before=$(mktemp -d "${DROP%/*}/.vps-init.XXXXXX")
  HAD_STATE=0
  DROP_WRITTEN=0
  if [[ -f $STATE/managed ]]; then HAD_STATE=1; fi
  guard_changes rollback_ssh
  if [[ -f $DROP ]]; then cp -p -- "$DROP" "$before/drop"; fi
  save_original
  tmp=$before/new
  cat >"$tmp" <<EOF
# ${SIGNATURE}（vps-init）；撤销：vps-init.sh ssh --undo
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
PermitRootLogin prohibit-password
EOF
  chmod 600 "$tmp"
  DROP_WRITTEN=1
  mv -f "$tmp" "$DROP"

  # 3. 校验语法，再按「root + 当前来源地址」计算最终生效值（会套用 Match 规则），全部通过才重载
  sshd -t || die "sshd 语法检查未通过"
  effective=$(root_effective_config 2>&1) ||
    die "无法读取 sshd 最终生效配置"
  for setting in "pubkeyauthentication yes" "passwordauthentication no" "kbdinteractiveauthentication no"; do
    grep -qx "$setting" <<<"$effective" || die "最终生效值不是「${setting}」（可能被 Match 规则或更早的配置覆盖）"
  done
  # OpenSSH 8.7 以前，ChallengeResponseAuthentication 会重新打开键盘交互（密码）认证
  if grep -q '^challengeresponseauthentication ' <<<"$effective"; then
    grep -qx 'challengeresponseauthentication no' <<<"$effective" ||
      die "ChallengeResponseAuthentication 仍是开启状态"
  fi
  grep -Eqx 'permitrootlogin (prohibit-password|without-password)' <<<"$effective" ||
    die "root 仅密钥登录的策略没有生效"
  uses_auth_file "$effective" || die "AuthorizedKeysFile 没有读取 $AUTH"
  awk '$1 == "authenticationmethods" {for (i=2; i<=NF; i++) if ($i == "any" || $i == "publickey") ok=1} END {exit !ok}' <<<"$effective" ||
    die "AuthenticationMethods 不允许单凭一把公钥登录"
  reload_sshd || die "重载 sshd 失败"
}

# ---------- 状态与预览 ----------
# 读取 sshd 当前设置：PW（密码登录是否关闭）、ROOT（root 登录策略）、NKEYS（root 公钥数）
read_facts() {
  local eff
  eff=$(root_effective_config 2>/dev/null) || return 1
  if grep -qx 'passwordauthentication no' <<<"$eff" && grep -qx 'kbdinteractiveauthentication no' <<<"$eff"; then
    PW=closed
  else
    PW=open
  fi
  case $(awk '$1 == "permitrootlogin" {print $2}' <<<"$eff") in
    no) ROOT='禁止登录' ;;
    prohibit-password | without-password) ROOT='仅密钥' ;;
    forced-commands-only) ROOT='仅限指定命令' ;;
    *) ROOT='允许密码' ;;
  esac
  NKEYS=$(list_auth | grep -c . || true)
}

summary() {
  is_root || { echo '需要 root'; return 0; }
  command_exists sshd || { ui_bad '未安装 sshd'; echo; return 0; }
  read_facts || { ui_bad '无法读取配置'; echo; return 0; }
  if [[ $PW == closed ]]; then ui_good '密码登录已关闭'; else ui_bad '密码登录开启中'; fi
  printf ' · root %s · %s 把公钥\n' "$ROOT" "$NKEYS"
}

status() {
  ui_title "SSH"
  is_root || { log_info "需要 root 才能读取 SSH 配置"; return 0; }
  command_exists sshd || { log_warn "未安装 sshd"; return 0; }
  read_facts || { log_warn "无法读取 sshd 配置"; return 0; }
  ui_kv "版本" "$(sshd_version)"
  ui_kv "端口" "$(detect_ssh_port || echo 未知)"
  ui_kv "密码登录" "$(if [[ $PW == closed ]]; then ui_good 已关闭; else ui_bad 开启中; fi)"
  ui_kv "root 登录" "$ROOT"
  ui_kv "root 公钥" "$NKEYS 把"
  ui_kv "本工具配置" "$(if [[ -f $DROP ]] && grep -Fq "$SIGNATURE" "$DROP"; then echo "已应用（${DROP}）"; else echo 未应用; fi)"
}

preview() {
  local ver port include_text drop_text syntax_text key_text pw_users
  local has_warn=0 drop_managed=0 total_keys=0 normal_keys=0 restricted_keys=0
  ui_title "SSH 密钥登录预览（只读）" "仅读取本机配置，不做任何修改"

  if ! command_exists sshd; then
    ui_kv "SSH 服务" "$(ui_bad 未安装 sshd)"
    printf '\n'
    log_warn "结论：需先安装 openssh-server"
    return 0
  fi

  ver=$(sshd_version)
  port=$(detect_ssh_port 2>/dev/null || true)
  if [[ -r /etc/ssh/sshd_config ]]; then
    if grep -Eiq '^[[:space:]]*Include[[:space:]].*sshd_config\.d' /etc/ssh/sshd_config; then
      include_text=$(ui_good 支持)
    else
      include_text=$(ui_bad '未启用（OpenSSH 8.2 以下的老系统）')
      has_warn=1
    fi
  else
    include_text='无法读取 /etc/ssh/sshd_config'
  fi

  if [[ -L $DROP || (-e $DROP && ! -f $DROP) ]]; then
    drop_text=$(ui_bad "异常符号链接或非普通文件（${DROP}）")
    has_warn=1
  elif [[ -e $DROP ]]; then
    if [[ -r $DROP ]] && grep -Fq "$SIGNATURE" "$DROP"; then
      drop_text="$(ui_good 本工具管理)（${DROP}）"
      drop_managed=1
    elif [[ -r $DROP ]]; then
      drop_text=$(ui_bad "存在第三方配置（${DROP}），需先检查或备份")
      has_warn=1
    else
      drop_text="存在文件（${DROP}），无权读取"
    fi
  else
    drop_text='未创建'
  fi

  ui_section "基础环境"
  ui_kv "SSH 版本" "${ver:-未知}"
  ui_kv "SSH 端口" "${port:-未唯一确定}"
  ui_kv "配置目录" "$include_text"
  ui_kv "配置文件" "$drop_text"

  if ! is_root; then
    printf '\n'
    ui_hint "sshd -T 完整检查、root 公钥及生效登录策略需要 root 权限"
    return 0
  fi

  if ! command_exists ssh-keygen; then
    log_warn "未找到 ssh-keygen，无法校验公钥"
    has_warn=1
  fi

  if [[ -d /run/sshd || ! -f /etc/debian_version ]]; then
    if sshd -t >/dev/null 2>&1; then
      syntax_text=$(ui_good 通过)
    else
      syntax_text=$(ui_bad '未通过（请先修复 sshd 配置）')
      has_warn=1
    fi
  else
    syntax_text='缺少 /run/sshd（运行向导时会自动创建）'
  fi
  ui_kv "语法检查" "$syntax_text"

  ui_section "当前策略与公钥"
  if read_facts; then
    ui_kv "密码登录" "$(if [[ $PW == closed ]]; then ui_good 已关闭; else ui_bad 开启中; fi)"
    ui_kv "root 登录" "$ROOT"
  else
    ui_kv "生效策略" "$(ui_bad 无法读取 sshd -T)"
    has_warn=1
  fi

  if [[ -L $ROOT_HOME/.ssh || -L $AUTH || (-e $AUTH && ! -f $AUTH) ]]; then
    key_text=$(ui_bad '公钥路径包含符号链接或不是普通文件，需先核对')
    has_warn=1
  else
    if [[ -f $AUTH ]]; then
      total_keys=$(list_auth | grep -c . || true)
      if [[ -s $AUTH ]]; then
        normal_keys=$(awk '$1 ~ /^(ssh-|ecdsa-|sk-)/ {print}' "$AUTH" | ssh-keygen -lf - 2>/dev/null | grep -c . || true)
      fi
      if ((total_keys > normal_keys)); then
        restricted_keys=$((total_keys - normal_keys))
      fi
    fi
    if ((normal_keys > 0 && restricted_keys > 0)); then
      key_text="共 ${total_keys} 把（可用普通公钥 ${normal_keys} 把，带限制选项 ${restricted_keys} 把）"
    elif ((normal_keys > 0)); then
      key_text="可用普通公钥 ${normal_keys} 把"
    elif ((restricted_keys > 0)); then
      key_text="$(ui_bad "仅 ${restricted_keys} 把带限制选项公钥")（不能直接用于登录）"
    else
      key_text='无'
    fi
  fi
  ui_kv "root 公钥" "$key_text"

  pw_users=$(password_users_list)
  ui_kv "无公钥用户" "${pw_users:-无}"
  if [[ -n $pw_users && ${PW:-open} != closed ]]; then
    ui_hint "关闭密码登录后，这些普通用户将无法用密码通过 SSH 登录：$pw_users"
  fi

  printf '\n'
  if ((has_warn)); then
    log_warn "结论：需先处理上述警告"
  elif [[ ${PW:-open} == closed ]] && ((drop_managed || normal_keys > 0)); then
    log_ok "结论：已开启仅密钥登录，无需重复配置"
  elif ((normal_keys > 0)); then
    log_ok "结论：已就绪，可运行 ssh 向导（或使用 --use-existing 复用已有公钥）"
  else
    log_ok "结论：已就绪，可运行 ssh 向导（请准备好至少一把公钥）"
  fi
}

# ---------- 交互向导 ----------
wizard() {
  local existing choice src user rc ssh_port pw_hint='' test_ip test_port test_cmd
  ui_title "SSH 密钥登录" "为 root 安装公钥并关闭密码登录。确认之前不会做任何修改。"

  ui_step 1 4 "检查环境"
  precheck
  detect_os
  ssh_port=$(detect_ssh_port 2>/dev/null || true)
  if read_facts 2>/dev/null; then
    if [[ $PW == closed ]]; then pw_hint=' · 密码登录已关闭'; else pw_hint=' · 密码登录开启中'; fi
  fi
  log_ok "$OS_NAME · $(sshd_version)${ssh_port:+ · 端口 ${ssh_port}}${pw_hint}"
  ui_hint "关闭密码登录会对本机所有用户生效，不只是 root"
  existing=$(list_auth)
  if [[ -n $existing ]]; then
    log_info "root 已有 $(grep -c . <<<"$existing") 把公钥："
    print_keys <<<"$existing"
  else
    log_info "root 目前没有公钥"
  fi

  ui_step 2 4 "添加公钥"
  while :; do
    ui_item 1 "粘贴公钥" "Termius 或 ~/.ssh/id_ed25519.pub 里的内容"
    ui_item 2 "从 GitHub 导入" "github.com/用户名.keys 上的全部公钥"
    if [[ -n $existing ]] && ((${#KEYS[@]} == 0)); then ui_item 3 "使用已有公钥" "不添加新公钥"; fi
    choice=$(ask "请选择 [1]：")
    case ${choice//[[:space:]]/} in
      '' | 1) src=$(ask "粘贴公钥后回车：") ;;
      2)
        user=$(ask "GitHub 用户名：")
        user=${user//[[:space:]]/}
        rc=0
        src=$(fetch "gh:$user") || rc=$?
        if ((rc == 2)); then
          continue
        elif ((rc != 0)); then
          log_error "获取失败：请检查用户名和网络"
          continue
        fi
        log_warn "将导入 $user 账号上的全部公钥，每一把都能以 root 登录"
        ;;
      3)
        if [[ -n $existing ]] && ((${#KEYS[@]} == 0)); then break; fi
        log_error "请输入列表中的数字"; continue
        ;;
      *) log_error "请输入列表中的数字"; continue ;;
    esac
    add_keys "$src" || continue
    confirm "还要添加其他公钥吗？" || break
  done

  ui_step 3 4 "确认"
  if ((${#KEYS[@]})); then log_info "• 添加上面 ${#KEYS[@]} 把公钥（已存在的自动跳过）"; fi
  log_info "• 关闭所有用户的密码登录和键盘交互认证（不只是 root）"
  log_info "• root 只能用密钥登录"
  log_info "• 配置写入 ${DROP}，撤销登录策略会保留已添加的公钥"
  warn_password_users
  confirm "确认执行？" || die "已取消，没有做任何修改"

  ui_step 4 4 "应用"
  apply
  log_ok "已启用密钥登录，密码登录已关闭"

  test_ip=$(detect_primary_ip)
  test_ip=${test_ip:-<服务器IP>}
  test_port=$(detect_ssh_port 2>/dev/null || true)
  if [[ -n $test_port && $test_port != 22 ]]; then
    test_cmd="ssh -p ${test_port} root@${test_ip}"
  else
    test_cmd="ssh root@${test_ip}"
  fi
  printf '\n'
  log_info "测试命令参考：${test_cmd}"
  verify_connection "请用密钥登录。新窗口登录成功了吗？" || return 0
  commit_ssh
  log_ok "完成。如需撤销：$(cmd_hint ssh --undo)"
}

main() {
  case ${1-} in
    -h | --help) usage; return 0 ;;
    --check | --dry-run)
      (($# == 1)) || die "用法：ssh.sh --check"
      preview
      return 0
      ;;
    status) status; return 0 ;;
    summary) summary; return 0 ;;
  esac
  require_root
  (($# <= 1)) || die "参数过多：公钥请整体加引号"
  lock_module ssh
  case ${1-} in
    '')
      has_tty || die "需要交互终端；自动化请直接传入公钥，例如：ssh.sh 'ssh-ed25519 AAAA…'"
      wizard
      ;;
    --undo) undo ;;
    *)
      local src
      precheck
      if [[ $1 != --use-existing ]]; then
        src=$(fetch "$1") || die "获取公钥失败"
        add_keys "$src" || exit 1
      fi
      warn_password_users
      apply
      commit_ssh
      log_ok "已启用密钥登录，密码登录已关闭"
      log_warn "请保持当前连接，另开窗口确认密钥能登录后再退出"
      ;;
  esac
}

main "$@"
