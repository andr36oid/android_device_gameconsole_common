# No IIdentityCredentialStore HAL and no app uses identity credentials.
LOCAL_PATH := $(call my-dir)

include $(CLEAR_VARS)
LOCAL_MODULE := remove-credstore
EXECUTABLES.remove-credstore.OVERRIDES := credstore
include $(BUILD_PHONY_PACKAGE)
