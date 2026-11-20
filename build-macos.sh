#!/bin/bash
# build-macos.sh —— 在 macOS 上一键构建 ThermalGuard
#
# 用法：
#   ./build-macos.sh              # 默认 roothide 包，arm64 + arm64e
#   ./build-macos.sh rootless     # 换打包方案：rootless / rootful / roothide
#   ARCHS="arm64" ./build-macos.sh roothide    # 只编单架构
set -euo pipefail
cd "$(dirname "$0")"

SCHEME="${1:-roothide}"
ARCHS="${ARCHS:-arm64 arm64e}"
export THEOS="${THEOS:-$HOME/theos}"

if [ ! -d "$THEOS" ]; then
  echo "找不到 theos：$THEOS"
  echo "装法：bash -c \"\$(curl -fsSL https://raw.githubusercontent.com/theos/theos/master/bin/install-theos)\""
  echo "或 export THEOS=/你的/theos 路径"
  exit 1
fi

echo "== 1/4 纯 C 单元测试 =="
for pair in "TGCurve:test_curve" "TGSafetyCore:test_guard" "TGHistoryCore:test_history" "TGSafeBoot:test_safeboot"; do
  src="${pair%%:*}"; test="${pair##*:}"
  cc -std=c11 -Wall -Wextra -O2 "src/$src.c" "tests/$test.c" -lm -o "/tmp/$test"
  printf "  %-16s " "$src"
  "/tmp/$test" | tail -1
done

echo "== 2/4 Python 镜像测试 =="
python3 tests/test_curve_mirror.py | tail -1

echo "== 3/4 plist 校验 =="
python3 - <<'PY'
import plistlib, glob, sys
ok = True
for f in sorted(glob.glob('**/*.plist', recursive=True)):
    try:
        plistlib.load(open(f, 'rb'))
    except Exception as e:
        ok = False
        print("  FAIL", f, e)
print("  plists:", "ALL OK" if ok else "FAILED")
sys.exit(0 if ok else 1)
PY

echo "== 3.5/4 Tweak.x（Logos 展开后编译）=="
python3 tools/verify_tweak.py

echo "== 4/4 theos 打包 =="
chmod 0755 layout/DEBIAN/postinst
chmod 0644 layout/DEBIAN/control
make clean >/dev/null 2>&1 || true
make package FINALPACKAGE=1 ARCHS="$ARCHS" \
     THEOS_PACKAGE_SCHEME="$SCHEME" STRIP=0 OPTFLAG=-O2
echo
ls -l packages/
echo
echo "产物：$(pwd)/packages/"
