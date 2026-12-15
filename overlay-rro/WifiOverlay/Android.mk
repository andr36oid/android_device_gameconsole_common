LOCAL_PATH := $(call my-dir)
include $(CLEAR_VARS)

# The hotspot keeps the console's real Wi-Fi MAC. Station MAC randomization is off on these consoles, so after a
# randomized hotspot nothing gave wlan0 its own MAC back and the console rejoined the home Wi-Fi under a new address
# (2026-12-13, R36 Ultra: .168 became .187/.188).
LOCAL_PRODUCT_MODULE := true
LOCAL_CERTIFICATE := platform
LOCAL_RESOURCE_DIR := $(LOCAL_PATH)/res
LOCAL_PACKAGE_NAME := andr36oidWifiOverlay
LOCAL_SDK_VERSION := current

include $(BUILD_RRO_PACKAGE)
