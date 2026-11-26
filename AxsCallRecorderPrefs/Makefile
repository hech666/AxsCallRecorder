include ../AxsCallRecorderBuild.mk
include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = AxsCallRecorderPrefs
AxsCallRecorderPrefs_FILES = $(wildcard *.m)
AxsCallRecorderPrefs_CFLAGS = -fobjc-arc -I../Sources
AxsCallRecorderPrefs_FRAMEWORKS = UIKit Foundation CoreFoundation
AxsCallRecorderPrefs_PRIVATE_FRAMEWORKS = Preferences
ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
AxsCallRecorderPrefs_LIBRARIES += roothide
endif
AxsCallRecorderPrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk
