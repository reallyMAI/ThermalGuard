# SDK 版本写死 16.5，不能用 `latest`：
# theos 会把 Xcode 自带的 iOS 17/18 SDK 也算进候选，那些 SDK 没有
# System/Library/PrivateFrameworks（缺 Preferences / HID 的 .tbd），
# 链接面板 bundle 时会报 `framework 'Preferences' not found`。
# 详见根 Makefile 的说明。
TARGET = iphone:clang:16.5:15.0
# 与主 tweak 一致（arm64e 见根 Makefile 注释）；CI 会用命令行 ARCHS 覆盖
ARCHS = arm64 arm64e
include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = ThermalGuardPrefs

# 曲线/记录/保护的核心是纯 C，tweak 侧和设置面板侧共用同一份源码，
# 保证「面板里预览的曲线」和「实际执行的曲线」不是两套实现。
#
# Sources/TGHistoryCore.c 只是一个 shim（#include ../../src/TGHistoryCore.c），
# 目的是让 .o 落在 prefs 自己的 obj 目录里 —— 直接引用 ../src/xxx.c 会让
# theos 生成越界的对象路径而构建失败。
$(BUNDLE_NAME)_FILES = $(wildcard Sources/*.m) $(wildcard Sources/*.c)
$(BUNDLE_NAME)_VERSION = 1.0.9
$(BUNDLE_NAME)_INSTALL_PATH = /Library/PreferenceBundles
$(BUNDLE_NAME)_FRAMEWORKS = UIKit Foundation IOKit
$(BUNDLE_NAME)_PRIVATE_FRAMEWORKS = Preferences HID
$(BUNDLE_NAME)_CFLAGS = -fobjc-arc -I../src \
                        -Wno-nullability-completeness -Wno-expansion-to-defined

include $(THEOS_MAKE_PATH)/bundle.mk
