# SMS/MMS and APN database; no radio, no phone process, no SMS app.
LOCAL_PATH := $(call my-dir)

include $(CLEAR_VARS)
LOCAL_MODULE := remove-TelephonyProvider
EXECUTABLES.remove-TelephonyProvider.OVERRIDES := TelephonyProvider
include $(BUILD_PHONY_PACKAGE)
