#!/usr/bin/env bash
# 只使用临时目录和本地压缩包，不联网、不需要 root。
set -Eeuo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work"/{tmp,bin,src/lib,src/modules,standalone}
export TMPDIR=$work/tmp ARCHIVE=$work/complete.tgz RAN=$work/ran
for cmd in bash mktemp tar gzip rm cp dirname cat; do ln -s "$(command -v "$cmd")" "$work/bin/$cmd"; done

cat >"$work/src/vps-init.sh" <<'EOF'
printf '%s\n' "$VPS_INIT_REF" "$@" >"$RAN"
exit "${SCRIPT_RC:-0}"
EOF
tar -czf "$work/incomplete.tgz" -C "$work" src
for file in lib/common modules/{system,ssh,firewall}; do echo : >"$work/src/$file.sh"; done
tar -czf "$ARCHIVE" -C "$work" src

cat >"$work/bin/wget" <<'EOF'
#!/bin/sh
out='' url=''
while [ "$#" -gt 0 ]; do
  case $1 in
    -o|-O) out=$2; shift ;;
    -qO-|-O-) out='-' ;;
    https://codeload.github.com/dagenduizhanga/vps-init/tar.gz/*|https://raw.githubusercontent.com/dagenduizhanga/vps-init/*/install.sh) url=$1 ;;
  esac
  shift
done
case $url in
  */install.sh)
    [ "$out" = '-' ] || exit 3
    cat "$ROOT_INSTALL"
    exit "${DOWNLOAD_RC:-0}"
    ;;
esac
[ "${url##*/}" = "${VPS_INIT_REF##*/}" ] || exit 2
cp "$ARCHIVE" "$out" || exit 3
exit "${DOWNLOAD_RC:-0}"
EOF
chmod +x "$work/bin/wget"
cp "$ROOT/ssh-key-only.sh" "$work/standalone/ssh-key-only.sh"
boot() { PATH=$work/bin bash "$ROOT/install.sh" "$@"; }
reject() {
  if boot status >/dev/null 2>&1 || [[ -f $RAN ]]; then echo "不应执行：$1" >&2; exit 1; fi
  echo "  ✓ $1"
}

boot status
[[ $(cat "$RAN") == $'main\nstatus' ]]
echo '  ✓ 仅有 wget 时可启动，默认使用 main'
rm -f "$RAN"
ROOT_INSTALL=$ROOT/install.sh PATH=$work/bin bash "$work/standalone/ssh-key-only.sh" 'ssh-ed25519 AAAA'
[[ $(cat "$RAN") == $'main\nssh\nssh-ed25519 AAAA' ]]
echo '  ✓ 仅有 wget 时 ssh-key-only.sh 可回退 wget 启动'
mv "$work/bin/wget" "$work/bin/curl"
VPS_INIT_REF=feature/check boot ssh '一行 带 空格'
[[ $(cat "$RAN") == $'feature/check\nssh\n一行 带 空格' ]]
echo '  ✓ curl 保留分支和参数边界'
rc=0
SCRIPT_RC=19 boot status || rc=$?
[[ $rc == 19 ]]
echo '  ✓ 透传子命令退出码'
rm -f "$RAN"
DOWNLOAD_RC=18 reject '下载报错时即使文件可解压也不执行'
ARCHIVE=$work/incomplete.tgz reject '缺少模块时不执行'
ARCHIVE=$work/src/vps-init.sh reject '损坏的压缩包不执行'
VPS_INIT_REF=../main reject '拒绝非法版本路径'
[[ -z $(ls -A "$TMPDIR") ]]
echo '  ✓ 正常结束和出错后都清理临时目录'
