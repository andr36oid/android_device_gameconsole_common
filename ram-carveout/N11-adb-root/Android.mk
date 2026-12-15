# Rooted debugging is off by design; adbd only asks this service on 'adb root'.
LOCAL_PATH := $(call my-dir)

include $(CLEAR_VARS)
LOCAL_MODULE := remove-adb_root
EXECUTABLES.remove-adb_root.OVERRIDES := adb_root
include $(BUILD_PHONY_PACKAGE)
