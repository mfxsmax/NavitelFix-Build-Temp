ARCHS = arm64
TARGET = iphone:latest:15.0
THEOS_PACKAGE_SCHEME = roothide
INSTALL_TARGET_PROCESSES = navitel

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = NavitelFix
NavitelFix_FILES = NavitelFix.mm
NavitelFix_FRAMEWORKS = Foundation UIKit
NavitelFix_LIBRARIES = substrate
NavitelFix_CFLAGS = -fobjc-arc -std=gnu++17 -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/tweak.mk
