# storaged keeps per-app I/O statistics for dumpsys and statsd; statsd is not
# running on these images and nobody reads dumpsys storaged.
LOCAL_PATH := $(call my-dir)

include $(CLEAR_VARS)
LOCAL_MODULE := remove-storaged
EXECUTABLES.remove-storaged.OVERRIDES := storaged
include $(BUILD_PHONY_PACKAGE)
