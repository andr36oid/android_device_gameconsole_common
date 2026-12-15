LOCAL_PATH := $(call my-dir)

# Dolphin's Sys folder (game fixes, fonts, shaders) for the GameCube libretro core, read-only in
# /system/etc/gameconsole/dolphin-emu/Sys. The core takes it when the BIOS folder on the card has no
# dolphin-emu/Sys of its own (scripts/cores/dolphin-system-sys.patch). Not copied to the card:
# its 2000 small files fill 276 MB of a card with large clusters. Shipped hidden with the core.
include $(CLEAR_VARS)
LOCAL_MODULE := gameconsole-dolphin-sys
LOCAL_MODULE_CLASS := ETC
LOCAL_MODULE_TAGS := optional
LOCAL_MODULE_PATH := $(TARGET_OUT_ETC)/gameconsole/dolphin-emu
LOCAL_MODULE_STEM := NOTICE.txt
LOCAL_SRC_FILES := NOTICE.txt
LOCAL_ADDITIONAL_DEPENDENCIES := $(LOCAL_PATH)/dolphin-sys.tar.xz
LOCAL_POST_INSTALL_CMD := \
    rm -rf $(TARGET_OUT_ETC)/gameconsole/dolphin-emu/Sys && \
    tar -xJf $(LOCAL_PATH)/dolphin-sys.tar.xz -C $(TARGET_OUT_ETC)/gameconsole/dolphin-emu
include $(BUILD_PREBUILT)
