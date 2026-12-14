# ---------------------------------------------------------------------------
# ThermalGuard —— iOS 越狱温控 + 充电功率管家
#   本机（Windows）无 iOS SDK：编译走 GitHub Actions（推荐）或 WSL theos
# ---------------------------------------------------------------------------

export THEOS_DEVICE_IP   = localhost
export THEOS_DEVICE_PORT = 2222

# 只注入 thermalmonitord —— 实机验证过的落点
INSTALL_TARGET_PROCESSES = thermalmonitord

# SDK 版本必须写死，不能用 `latest`。
#
# theos 解析 SDK 时会同时扫 $THEOS/sdks 和 Xcode 自带的 SDK（THEOS_PLATFORM_SDK_ROOT），
# `latest` 取两边最高的那个。装了完整 Xcode 的机器（包括 CI runner）会拿到 iOS 17/18，
# 那些 SDK 把 System/Library/PrivateFrameworks 裁掉了 —— 面板 bundle 链接
# Preferences / HID 会直接报 `framework 'Preferences' not found`。
# 钉死 16.5 就只用 $THEOS/sdks 里那份完整的 SDK。
#
# 注意 theos 里 SDKVERSION 变量优先级最低：
#   _SDKVERSION := $(or $(TARGET 里的 SDK 参数), $(SDKVERSION_arch), $(SDKVERSION))
# 所以 TARGET 写了 latest 时，命令行传 SDKVERSION=16.5 是无效的，必须改这里。
ifeq ($(THEOS_PACKAGE_SCHEME),rootless)
  TARGET = iphone:clang:16.5:15.0
else ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
  TARGET = iphone:clang:16.5:15.0
else
  TARGET = iphone:clang:16.5:14.0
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
                      src/TGSafetyCore.c src/TGHistoryCore.c \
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

# roothide：substrate 依赖必须写成 @loader_path/.jbroot/usr/lib/libsubstrate.dylib
#
# 实测（iPhone 15 Pro / iOS 16.5.1 / Relaxin roothide）：
#   绝对路径 /Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate
#   在 thermalmonitord 这类平台进程的加载上下文里不存在，dyld 直接报
#     Library not loaded: /Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate
#   而 systemhook 会把它当成「加载失败」静默跳过 —— 表现为插件完全不运行、
#   状态文件不刷新、且没有任何崩溃日志（很容易被误判成信任缓存问题）。
#   同目录下能正常工作的插件（SingleVPN / iapstore / libsupervip / vpnplus）
#   全部使用 @loader_path/.jbroot/usr/lib/libsubstrate.dylib。
#
# 只在 roothide 架构上改写；rootless（iphoneos-arm64）保持原样，
# 那边的 /Library/Frameworks/... 由 rootless-compat 正常解析。
ifeq ($(THEOS_PACKAGE_ARCH),iphoneos-arm64e)
after-stage::
	@for f in "$(THEOS_STAGING_DIR)/Library/MobileSubstrate/DynamicLibraries/"*.dylib; do \
	  [ -f "$$f" ] || continue; \
	  if otool -L "$$f" 2>/dev/null | grep -q "CydiaSubstrate.framework/CydiaSubstrate"; then \
	    install_name_tool -change \
	      /Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate \
	      @loader_path/.jbroot/usr/lib/libsubstrate.dylib "$$f"; \
	    echo ">> roothide: 已改写 substrate 依赖 $$(basename $$f)"; \
	  fi; \
	done
endif

SUBPROJECTS += prefs
SUBPROJECTS += sb
include $(THEOS_MAKE_PATH)/aggregate.mk

after-package::
	@echo ">> packages: $(THEOS_PROJECT_DIR)/packages"
