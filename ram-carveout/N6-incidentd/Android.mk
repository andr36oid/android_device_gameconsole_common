# Incident reports are only taken for bugreports and statsd (not running).
LOCAL_PATH := $(call my-dir)

include $(CLEAR_VARS)
LOCAL_MODULE := remove-incidentd
EXECUTABLES.remove-incidentd.OVERRIDES := incidentd
include $(BUILD_PHONY_PACKAGE)
