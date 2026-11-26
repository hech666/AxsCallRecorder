AXS_CALLRECORDER_RT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
include ../AxsCallRecorderBuild.mk
AXS_CALLRECORDER_LAME_PREFIX ?= $(AXS_CALLRECORDER_RT_DIR)/../MP3Helper/PreservedLAME/arm64e
include $(THEOS)/makefiles/common.mk
TOOL_NAME = AxsCallRecorderRealtime
AxsCallRecorderRealtime_FILES = main.mm AxsCallRecorderPCM.cpp
AxsCallRecorderRealtime_CFLAGS = -fobjc-arc -Wall -Wextra -I../Sources -I$(AXS_CALLRECORDER_LAME_PREFIX)/include
AxsCallRecorderRealtime_CCFLAGS = -std=c++17
AxsCallRecorderRealtime_LDFLAGS = $(AXS_CALLRECORDER_LAME_PREFIX)/lib/libmp3lame.a
AxsCallRecorderRealtime_FRAMEWORKS = Foundation AVFAudio AudioToolbox CoreFoundation
AxsCallRecorderRealtime_INSTALL_PATH = /usr/local/bin
AxsCallRecorderRealtime_CODESIGN_FLAGS = -S"$(AXS_CALLRECORDER_RT_DIR)/entitlements.plist"
include $(THEOS_MAKE_PATH)/tool.mk

after-AxsCallRecorderRealtime-stage::
	$(ECHO_NOTHING)python3 "$(AXS_CALLRECORDER_RT_DIR)/stage-relink.py" "$(THEOS_OBJ_DIR)" "$(AXS_CALLRECORDER_LAME_PREFIX)"; mkdir -p "$(THEOS_STAGING_DIR)/usr/share/doc/AxsCallRecorder"; cp "$(AXS_CALLRECORDER_RT_DIR)/../MP3Helper/LAME-COPYING" "$(THEOS_STAGING_DIR)/usr/share/doc/AxsCallRecorder/LAME-COPYING"$(ECHO_END)
