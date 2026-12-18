#!/usr/bin/env bash
# 旧版入口，保留兼容：等同于 vps-init ssh，参数原样转发。
# 在仓库里运行时直接调用模块；通过 bash <(curl …) 远程运行时，经 install.sh 下载完整项目。
set -Eeuo pipefail
dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
if [[ -f $dir/modules/ssh.sh ]]; then
  exec bash "$dir/modules/ssh.sh" "$@"
fi
url="https://raw.githubusercontent.com/dagenduizhanga/vps-init/${VPS_INIT_REF:-main}/install.sh"
if command -v curl >/dev/null 2>&1; then
  installer=$(curl -q --proto '=https' --tlsv1.2 -gfsSL --retry 2 --retry-delay 1 --connect-timeout 10 --max-time 60 "$url") ||
    { echo "下载 vps-init 失败，请检查网络" >&2; exit 1; }
elif command -v wget >/dev/null 2>&1; then
  installer=$(wget --max-redirect=0 -qO- -T 30 -t 3 "$url") ||
    { echo "下载 vps-init 失败，请检查网络" >&2; exit 1; }
else
  echo "请先安装 curl 或 GNU Wget" >&2
  exit 1
fi
[[ -n $installer ]] || { echo "下载的启动器为空" >&2; exit 1; }
exec bash -c "$installer" install.sh ssh "$@"
