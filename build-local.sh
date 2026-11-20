#!/bin/bash
# build-local.sh —— 在本机（只有 Command Line Tools、无完整 Xcode）构建 ThermalGuard roothide deb
# 用法：
#   ./build-local.sh              # roothide，arm64 + arm64e
#   ./build-local.sh rootless     # 换方案
#   ARCHS="arm64" ./build-local.sh roothide
set -euo pipefail
cd "$(dirname "$0")"

SCHEME="${1:-roothide}"
ARCHS="${ARCHS:-arm64 arm64e}"

WORK="$(cd .. && pwd)"
export THEOS="${THEOS:-$WORK/theos}"
export TARGET_SDK_VERSION=16.5
export PATH="$WORK/toolchain/bin:$PATH"

echo "== 0/4 环境自检 =="
test -d "$THEOS/makefiles" || { echo "theos 缺失：$THEOS"; exit 1; }
test -d "$THEOS/sdks/iPhoneOS16.5.sdk" || { echo "SDK 缺失"; exit 1; }
echo "  theos: $THEOS"
echo "  sdk:   iPhoneOS16.5.sdk"
echo "  scheme: $SCHEME  archs: $ARCHS"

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
TG_SDK="$THEOS/sdks/iPhoneOS16.5.sdk" python3 tools/verify_tweak.py

echo "== 4/4 theos 打包 =="
chmod 0755 layout/DEBIAN/postinst
chmod 0644 layout/DEBIAN/control
make clean >/dev/null 2>&1 || true
# 已实测可装可注入的配置（与参考包 CPU Free 一致）：
#   布局 = rootless（包内 var/jb/... 前缀，roothide Bootstrap 原生兼容）
#   架构 = iphoneos-arm64e（本机 dpkg 系统架构是 iphoneos-arm64e）
#   dylib = fat arm64+arm64e，install_name=@rpath/ThermalGuard.dylib，
#           rpath 含 /var/jb/... 和 @loader_path/.jbroot/...
# 注意：不要用 THEOS_PACKAGE_SCHEME=roothide —— 它会去掉 var/jb 前缀，
#       这台机器的 dpkg 钩子不会处理，导致注入链断裂。
SCHEME=rootless
PACKAGE_ARCH="THEOS_PACKAGE_ARCH=iphoneos-arm64e"
make package FINALPACKAGE=1 ARCHS="$ARCHS" \
     THEOS_PACKAGE_SCHEME="$SCHEME" STRIP=0 OPTFLAG=-O2 \
     MODULESFLAGS= THEOS_PLATFORM_DEB_COMPRESSION_TYPE=gzip $PACKAGE_ARCH

echo "== 4.5/5 plist 转回 XML（theos FINALPACKAGE 会转 bplist，本机 PreferenceLoader 只认 XML）=="
for deb in packages/*.deb; do
  [ -f "$deb" ] && python3 tools/fix_plists_xml.py "$deb"
done

echo
ls -l packages/
echo
echo "产物：$(pwd)/packages/"