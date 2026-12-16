INSTALL_TARGET_PROCESSES = SpringBoard

ARCHS = arm64e

ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
CHOICY_ROOT_CFLAGS = -DROOTHIDE_BUILD=1
endif

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = ChoicySB

ChoicySB_FILES = $(wildcard *.x) $(wildcard *.m) ../Shared.m ../ChoicyPrefsMigrator.m
ChoicySB_CFLAGS = -fobjc-arc -Wno-unguarded-availability-new $(CHOICY_ROOT_CFLAGS)
ChoicySB_PRIVATE_FRAMEWORKS = BackBoardServices

include $(THEOS_MAKE_PATH)/tweak.mk
