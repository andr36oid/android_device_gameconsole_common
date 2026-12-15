# Media metrics only feed dumpsys media.metrics and statsd (not running).
LOCAL_PATH := $(call my-dir)

include $(CLEAR_VARS)
LOCAL_MODULE := remove-mediametrics
EXECUTABLES.remove-mediametrics.OVERRIDES := mediametrics
include $(BUILD_PHONY_PACKAGE)
