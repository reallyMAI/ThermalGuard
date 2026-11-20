TARGET = iphone:clang:latest:15.0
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
