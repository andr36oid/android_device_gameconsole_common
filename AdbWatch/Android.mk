# adbwatch: when adb stops after boot (which ends Wi-Fi debugging too), helper/andr36oid-adbwatch.sh writes who and
# what into /data/misc/andr36oid-adbwatch.log, and brings adb back while debugging is still switched on.

LOCAL_PATH := $(call my-dir)

include $(CLEAR_VARS)
LOCAL_MODULE := andr36oid-adbwatch
LOCAL_MODULE_CLASS := ETC
LOCAL_MODULE_TAGS := optional
LOCAL_MODULE_STEM := andr36oid-adbwatch.sh
LOCAL_SRC_FILES := helper/andr36oid-adbwatch.sh
LOCAL_INIT_RC := helper/andr36oid-adbwatch.rc
include $(BUILD_PREBUILT)

include $(CLEAR_VARS)
LOCAL_MODULE := andr36oid-restartlog
LOCAL_MODULE_CLASS := ETC
LOCAL_MODULE_TAGS := optional
LOCAL_MODULE_STEM := andr36oid-restartlog.sh
LOCAL_SRC_FILES := helper/andr36oid-restartlog.sh
include $(BUILD_PREBUILT)

include $(CLEAR_VARS)
LOCAL_MODULE := andr36oid-cardremount
LOCAL_MODULE_CLASS := ETC
LOCAL_MODULE_TAGS := optional
LOCAL_MODULE_STEM := andr36oid-cardremount.sh
LOCAL_SRC_FILES := helper/andr36oid-cardremount.sh
include $(BUILD_PREBUILT)
