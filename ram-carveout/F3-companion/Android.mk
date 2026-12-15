# Companion pairing (watches, phone companion apps) has no use here.
LOCAL_PATH := $(call my-dir)

include $(CLEAR_VARS)
LOCAL_MODULE := remove-CompanionDeviceManager
EXECUTABLES.remove-CompanionDeviceManager.OVERRIDES := CompanionDeviceManager
include $(BUILD_PHONY_PACKAGE)
