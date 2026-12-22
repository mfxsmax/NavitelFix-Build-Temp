ARCHS = arm64
TARGET = iphone:latest:15.0
THEOS_PACKAGE_SCHEME = roothide
INSTALL_TARGET_PROCESSES = navitel

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = MyNavitelProbe
MyNavitelProbe_FILES = MyNavitelProbe.m
MyNavitelProbe_FRAMEWORKS = Foundation
MyNavitelProbe_LIBRARIES = substrate
MyNavitelProbe_CFLAGS = -fobjc-arc -std=gnu11 -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/tweak.mk
