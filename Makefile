ifneq ($(filter rootless roothide,$(THEOS_PACKAGE_SCHEME)),)
TARGET = iphone:clang:16.5:15.0
else
TARGET = iphone:clang:13.7:8.0
endif

# roothide 构建：源码走 libroothide 的 jbroot 接口（见 ChoicyJbRoot.h）
ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
CHOICY_ROOT_CFLAGS = -DROOTHIDE_BUILD=1
endif

# 单切片 arm64e（Dopamine 隐根 / libhooker 环境）
ARCHS = arm64e
THEOS_PLATFORM_DEB_COMPRESSION_TYPE = xz

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = Choicy

Choicy_FILES = Tweak.c Tweak.s Util.c $(wildcard external/litehook/src/*.c) external/plist_parser/src/plist.c
Choicy_CFLAGS = -DTHEOS_LEAN_AND_MEAN -I./external/litehook/src -I./external/litehook/external/include -Iexternal/plist_parser/include $(CHOICY_ROOT_CFLAGS)

include $(THEOS_MAKE_PATH)/tweak.mk
SUBPROJECTS += ChoicyPrefs
SUBPROJECTS += ChoicySB
include $(THEOS_MAKE_PATH)/aggregate.mk

internal-stage::
	$(ECHO_NOTHING)mv "$(THEOS_STAGING_DIR)/Library/MobileSubstrate/DynamicLibraries/Choicy.dylib" "$(THEOS_STAGING_DIR)/Library/MobileSubstrate/DynamicLibraries/   Choicy.dylib" $(ECHO_END)
	$(ECHO_NOTHING)mv "$(THEOS_STAGING_DIR)/Library/MobileSubstrate/DynamicLibraries/Choicy.plist" "$(THEOS_STAGING_DIR)/Library/MobileSubstrate/DynamicLibraries/   Choicy.plist" $(ECHO_END)