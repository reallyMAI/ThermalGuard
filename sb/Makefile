# SDK 版本写死 16.5，不能用 `latest`：
# theos 会把 Xcode 自带的 iOS 17/18 SDK 也算进候选，那些 SDK 没有
# System/Library/PrivateFrameworks（缺 Preferences / HID 的 .tbd），
# 链接面板 bundle 时会报 `framework 'Preferences' not found`。
# 详见根 Makefile 的说明。
TARGET = iphone:clang:16.5:15.0
ARCHS = arm64 arm64e
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = ThermalGuardSB
$(TWEAK_NAME)_FILES = Tweak.x
$(TWEAK_NAME)_CFLAGS = -fobjc-arc -Wno-nullability-completeness -Wno-expansion-to-defined
$(TWEAK_NAME)_FRAMEWORKS = Foundation UIKit
# 注意：绝对不能加 -Wl,-undefined,dynamic_lookup
# roothide 会拒绝加载带该参数的 dylib，表现为「插件静默不生效」
$(TWEAK_NAME)_LDFLAGS =

include $(THEOS_MAKE_PATH)/tweak.mk
