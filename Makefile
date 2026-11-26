include AxsCallRecorderBuild.mk
INSTALL_TARGET_PROCESSES = SpringBoard MobilePhone WeChat
AxsCallRecorder_CCFLAGS = -std=c++17
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = AxsCallRecorder
AxsCallRecorder_FILES = $(wildcard Hooks/*.xm Sources/*.m Sources/*.mm)
AxsCallRecorder_CFLAGS = -fobjc-arc -I./Headers -I./Sources -Wall -Wextra
# Keep known baseline warnings visible; all other Theos -Werror diagnostics remain fatal.
AxsCallRecorder_CFLAGS += -Wno-error=deprecated-declarations -Wno-error=unused-parameter
AxsCallRecorder_FRAMEWORKS = UIKit QuartzCore CoreGraphics CoreFoundation Foundation AVFoundation CoreTelephony Contacts CallKit
AxsCallRecorder_LIBRARIES = substrate
ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
AxsCallRecorder_LIBRARIES += roothide
endif

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += AxsCallRecorderPrefs RealtimeHelper
include $(THEOS_MAKE_PATH)/aggregate.mk
