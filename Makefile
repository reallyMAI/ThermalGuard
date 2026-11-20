# ---------------------------------------------------------------------------
# ThermalGuard —— iOS 越狱温控 + 充电功率管家
#   参考：be-huge/insulation（GPL-3.0，Orion+Swift）与 CPU Free 5.2.0（闭源 ObjC）
#   本机（Windows）无 iOS SDK：编译走 GitHub Actions（推荐）或 WSL theos
# ---------------------------------------------------------------------------

export THEOS_DEVICE_IP   = localhost
export THEOS_DEVICE_PORT = 2222

# 只注入 thermalmonitord —— 与 insulation、CPU Free 完全一致的落点
INSTALL_TARGET_PROCESSES = thermalmonitord

ifeq ($(THEOS_PACKAGE_SCHEME),rootless)
  TARGET = iphone:clang:latest:15.0
else ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
  TARGET = iphone:clang:latest:15.0
else
  TARGET = iphone:clang:latest:14.0
endif

# 只编 arm64。arm64e 的 CFConstantString isa 指针带 ARM64_RELOC_AUTHENTICATED_POINTER
# (r_type=11)，非 Apple 的 ld64.lld（Ubuntu/WSL 的 lld，直到 21.x）都不支持，
# 链接必炸（INVALID relocation ... must be 0 bytes）。arm64 二进制在 arm64e
# 设备上照常运行，性能差异对本插件可忽略。CI 探针已按同一原因收紧。
ARCHS = arm64 arm64e
DEBUG = 0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = ThermalGuard

# .x 由 Logos 预处理；.c 必须显式列出（wildcard src/*.m 抓不到）
$(TWEAK_NAME)_FILES = src/Tweak.x $(wildcard src/*.m) \
                      src/TGCurve.c src/TGSafetyCore.c src/TGHistoryCore.c \
                      src/TGSafeBoot.c
# 编译参数说明（每一条都是踩过坑加的）：
#   -fno-objc-msgsend-selector-stubs  → Apple clang 专有，CI 的 Ubuntu clang 不认，绝不能加
#   -Wno-nullability-completeness     → SDK 的 signal.h / pthread.h 会触发，
#                                       theos 带 -Werror 时会直接编译失败
#   -Wno-expansion-to-defined         → SDK 的 pthread.h 同样是这问题
# 我们自己的头文件也已经用 NS_ASSUME_NONNULL_BEGIN/END 规范标注了。
$(TWEAK_NAME)_CFLAGS = -fobjc-arc \
                       -Wno-nullability-completeness -Wno-expansion-to-defined \
                       -Wno-deprecated-declarations -Isrc -DTG_DEBUG=1
# Foundation 必须显式列出：CI 的裸 clang 不会自动链接它
$(TWEAK_NAME)_FRAMEWORKS = Foundation CoreFoundation IOKit
$(TWEAK_NAME)_CODESIGN_FLAGS = -Sentitlements.plist

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += prefs
SUBPROJECTS += sb
include $(THEOS_MAKE_PATH)/aggregate.mk

after-package::
	@echo ">> packages: $(THEOS_PROJECT_DIR)/packages"
