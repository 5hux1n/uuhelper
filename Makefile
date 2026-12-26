export LC_ALL=C
ARCHS = arm64 arm64e
TARGET = iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME ?= rootless
FINALPACKAGE = 1

BASE_PACKAGE = uuhelper

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = uuhelper
uuhelper_FILES = Tweak.m UUSettings.m UUAlertShield.m Trampoline.S NativeFunctions.c KeyArray.swift
uuhelper_CFLAGS = -fobjc-arc -Wall -Wextra -Wno-unused-parameter -Wno-deprecated-declarations -Wno-cast-function-type-mismatch -fmodules-cache-path=/tmp/uuhelper-$(THEOS_PACKAGE_SCHEME)-modules
uuhelper_SWIFTFLAGS = -O -swift-version 5
uuhelper_FRAMEWORKS = UIKit Foundation QuartzCore
uuhelper_USE_SUBSTRATE = 0

ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
uuhelper_LDFLAGS += -Wl,-rpath,@loader_path/.jbroot/Library/Frameworks \
                    -Wl,-rpath,@loader_path/.jbroot/usr/lib
endif

include $(THEOS_MAKE_PATH)/tweak.mk

before-package::
ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
	@sed -i '' 's/^Package: .*/Package: $(BASE_PACKAGE).roothide/; s/^Name: .*/Name: uu 远控增强 (Roothide)/' $(THEOS_STAGING_DIR)/DEBIAN/control
endif
