#!/bin/bash
# install.sh —— 把构建好的 ThermalGuard deb 装到手机（roothide 越狱）
#
# 用法：
#   IP=192.168.1.100 ./install.sh              # 默认 root@IP:22
#   IP=192.168.1.100 SSH_USER=mobile ./install.sh   # 非 root 账号
#   PORT=2222 IP=... ./install.sh              # 自定义 SSH 端口
#   DEB=packages/xxx.deb IP=... ./install.sh   # 指定 deb
#
# 说明：
#   - roothide 的 bootstrap 目录是随机的 .jbroot-XXXX，dpkg 在 jbroot 里运行，
#     路径由 dpkg 自身决定，不需要（也不应该）写死 /var/jb。
#   - 依赖 mobilesubstrate 由 ElleKit 提供；本包不再硬依赖 preferenceloader，
#     因此 Sileo/apt 可以直接装，无需 --force-depends。
#   - 注意：SSH 用户名用 SSH_USER 环境变量传，不要用 USER（它是系统保留变量，
#     在这台 Mac 上值固定为本地用户名 mac，会被误当成要连的账号）。
set -euo pipefail
cd "$(dirname "$0")"

IP="${IP:-}"
SSH_USER="${SSH_USER:-root}"
PORT="${PORT:-22}"
DEB="${DEB:-$(ls packages/*.deb 2>/dev/null | head -1)}"

[ -n "$IP" ] || { echo "请设置 IP=手机IP（例：IP=192.168.1.100 ./install.sh）"; exit 1; }
[ -n "$DEB" ] && [ -f "$DEB" ] || { echo "找不到 deb：$DEB"; exit 1; }

echo "== 1/3 连通性 =="
ssh -o ConnectTimeout=5 -o StrictHostKeyChecking=no -p "$PORT" "$SSH_USER@$IP" 'uname -m && echo ssh-ok' \
  || { echo "SSH 连不上 $SSH_USER@$IP:$PORT —— 确认 roothide 的 SSH 端口（默认 22）"; exit 1; }

echo "== 2/3 传包 =="
scp -O -o StrictHostKeyChecking=no -P "$PORT" "$DEB" "$SSH_USER@$IP:/tmp/"

echo "== 3/3 安装 =="
DEBNAME="$(basename "$DEB")"
ssh -o StrictHostKeyChecking=no -p "$PORT" "$SSH_USER@$IP" "dpkg -i /tmp/$DEBNAME && rm -f /tmp/$DEBNAME"

echo
echo "✅ 安装完成。验证注入："
echo "  ssh -p $PORT $SSH_USER@$IP 'log show --last 2m --predicate \"eventMessage CONTAINS \\\"ThermalGuard\\\"\" --style compact | tail -30'"
echo "  期望看到：曲线自检通过 / 保护开关自检通过 / 就绪：mode=0 ..."