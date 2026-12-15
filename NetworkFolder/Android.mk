# The root half of Settings > Storage > Network folder. The page itself is in Android.bp.
LOCAL_PATH := $(call my-dir)

include $(CLEAR_VARS)
LOCAL_MODULE := andr36oid-netfolder
LOCAL_MODULE_CLASS := ETC
LOCAL_MODULE_TAGS := optional
LOCAL_MODULE_STEM := andr36oid-netfolder.sh
LOCAL_SRC_FILES := helper/andr36oid-netfolder.sh
LOCAL_INIT_RC := helper/andr36oid-netfolder.rc
include $(BUILD_PREBUILT)

include $(CLEAR_VARS)
LOCAL_MODULE := andr36oid-smbd
LOCAL_MODULE_CLASS := ETC
LOCAL_MODULE_TAGS := optional
LOCAL_MODULE_STEM := andr36oid-smbd.sh
LOCAL_SRC_FILES := helper/andr36oid-smbd.sh
include $(BUILD_PREBUILT)
