LOCAL_PATH := $(call my-dir)

include $(CLEAR_VARS)
LOCAL_MODULE := remove-Profiles
EXECUTABLES.remove-Profiles.OVERRIDES := Profiles
include $(BUILD_PHONY_PACKAGE)
