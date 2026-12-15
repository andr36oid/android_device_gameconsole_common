LOCAL_PATH := $(call my-dir)

# /system/gnu: bash and the GNU tools, htop, btop, nmap, tmux, byobu, Midnight Commander, apk, OpenSSH and others from Alpine
# Linux, for Remote Control's root terminal. They run natively with their own libraries beside
# them, and nothing of it is loaded until a shell is opened. smb is Samba's file server for
# Settings > Storage > Network folder. Made by tooling/gnu/pack.py, samba.py, mc.py and byobu.py.
include $(CLEAR_VARS)
LOCAL_MODULE := andr36oid-gnu
LOCAL_MODULE_CLASS := ETC
LOCAL_MODULE_TAGS := optional
LOCAL_MODULE_PATH := $(TARGET_OUT)/gnu
LOCAL_MODULE_STEM := NOTICE.txt
LOCAL_SRC_FILES := NOTICE.txt
LOCAL_ADDITIONAL_DEPENDENCIES := $(LOCAL_PATH)/gnu-aarch64.tar.xz
LOCAL_POST_INSTALL_CMD := \
    rm -rf $(TARGET_OUT)/gnu/bin $(TARGET_OUT)/gnu/lib $(TARGET_OUT)/gnu/libexec $(TARGET_OUT)/gnu/share $(TARGET_OUT)/gnu/etc $(TARGET_OUT)/gnu/smb $(TARGET_OUT)/gnu/s && \
    tar -xJf $(LOCAL_PATH)/gnu-aarch64.tar.xz -C $(TARGET_OUT)/gnu
include $(BUILD_PREBUILT)
