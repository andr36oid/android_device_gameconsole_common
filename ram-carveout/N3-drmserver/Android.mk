# drm.service.enabled is unset, so every DrmManagerClient is the no-op client
# and never talks to drmserver (DrmManagerClientImpl.cpp:56).
LOCAL_PATH := $(call my-dir)

include $(CLEAR_VARS)
LOCAL_MODULE := remove-drmserver
EXECUTABLES.remove-drmserver.OVERRIDES := drmserver
include $(BUILD_PHONY_PACKAGE)
