# chdman (MAME's CHD tool) for Yasaburo's "Compress to CHD" (2026-12-13): disc games
# (cue/gdi) to CHD on the console. Built with NDK r28 for arm64, android-30,
# c++_static, from github.com/charlesthobe/chdman 64e7213 (MAME 0.238 chdman,
# standalone CMake) with android-link.patch. GPL-2.0+ as a whole, see NOTICE.
LOCAL_PATH := $(call my-dir)
include $(CLEAR_VARS)
LOCAL_MODULE := chdman
LOCAL_MODULE_CLASS := EXECUTABLES
LOCAL_SRC_FILES := chdman
LOCAL_MODULE_TAGS := optional
LOCAL_MULTILIB := 64
LOCAL_CHECK_ELF_FILES := false
LOCAL_NOTICE_FILE := $(LOCAL_PATH)/NOTICE
include $(BUILD_PREBUILT)
