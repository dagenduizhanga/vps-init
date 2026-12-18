#!/usr/bin/env bash
# vps-init 远程启动器：下载源码到临时目录后运行，结束后自动清理，不在服务器上留下文件。
#
#   bash <(curl -fsSL https://raw.githubusercontent.com/dagenduizhanga/vps-init/main/install.sh) [命令]
#
# 固定到某个版本（分支、标签或提交），避免仓库更新带来意外变化：
#   VPS_INIT_REF=<版本> bash <(curl -fsSL https://raw.githubusercontent.com/dagenduizhanga/vps-init/<版本>/install.sh)
set -Eeuo pipefail

((BASH_VERSINFO[0] >= 4)) || { echo "需要 Bash 4 或更高版本" >&2; exit 1; }
for cmd in tar gzip mktemp; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "缺少 ${cmd}，请先安装" >&2; exit 1; }
done

export VPS_INIT_REF=${VPS_INIT_REF:-main}
[[ $VPS_INIT_REF =~ ^[a-zA-Z0-9_./+-]+$ && $VPS_INIT_REF != *..* ]] ||
  { echo "请指定有效的分支、标签或提交" >&2; exit 1; }
url="https://codeload.github.com/dagenduizhanga/vps-init/tar.gz/$VPS_INIT_REF"
tmp_dir=$(mktemp -d)
trap 'rm -rf -- "$tmp_dir"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# 先完整下载再解压，让重试能从头写入，避免把两次传输拼到同一条管道里。
archive=$tmp_dir/source.tar.gz
download() {
  if command -v curl >/dev/null 2>&1; then
    curl -q --proto '=https' --tlsv1.2 -fsSL --retry 2 --retry-delay 1 --connect-timeout 10 --max-time 120 -o "$archive" "$url"
  elif command -v wget >/dev/null 2>&1; then
    wget --max-redirect=0 -T 30 -t 3 -O "$archive" "$url"
  else
    echo "请先安装 curl 或 GNU Wget" >&2; exit 1
  fi
}

if [[ -t 2 ]]; then
  printf '  正在下载 vps-init（%s）…' "$VPS_INIT_REF" >&2
fi
rc=0
download || rc=$?
if ((rc != 0)); then
  if [[ -t 2 ]]; then printf '\r\e[K' >&2; fi
  echo "下载 vps-init（${VPS_INIT_REF}）失败，请检查网络" >&2
  exit 1
fi
tar -xzf "$archive" -C "$tmp_dir" --strip-components 1 || rc=$?
if [[ -t 2 ]]; then printf '\r\e[K' >&2; fi
if ((rc != 0)); then
  echo "源码包解压失败，请检查下载内容和 tar、gzip" >&2
  exit 1
fi
for file in vps-init.sh lib/common.sh modules/{system,ssh,firewall}.sh; do
  [[ -s $tmp_dir/$file ]] || { echo "源码包不完整：缺少 $file" >&2; exit 1; }
done

bash "$tmp_dir/vps-init.sh" "$@"
