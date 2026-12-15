LOCAL_PATH := $(call my-dir)

include $(CLEAR_VARS)
LOCAL_MODULE := PocketNative
LOCAL_MODULE_CLASS := APPS
LOCAL_MODULE_TAGS := optional
LOCAL_MODULE_SUFFIX := $(COMMON_ANDROID_PACKAGE_SUFFIX)
LOCAL_MULTILIB := 64
LOCAL_CERTIFICATE := PRESIGNED
LOCAL_SRC_FILES := PocketNative.apk
# Keep the signed, page-aligned ARM64 library inside the APK.
LOCAL_REPLACE_PREBUILT_APK_INSTALLED := $(LOCAL_PATH)/PocketNative.apk
LOCAL_DEX_PREOPT := false
LOCAL_NOTICE_FILE := $(LOCAL_PATH)/NOTICE.txt
LOCAL_REQUIRED_MODULES := PocketNativeRecompiler PocketNativeClang PocketNativeLld \
    PocketNativeLlvmLib PocketNativeClangLib PocketNativeCxxLib PocketNativeFfiLib \
    PocketNativeZstdLib PocketNativeStdint PocketNativeSharedFont
include $(BUILD_PREBUILT)

# The open-source 3DS system font, for games built on the console (they carry no sysdata/shared_font.bin).
include $(CLEAR_VARS)
LOCAL_MODULE := PocketNativeSharedFont
LOCAL_MODULE_CLASS := ETC
LOCAL_MODULE_TAGS := optional
LOCAL_SRC_FILES := font/shared_font.bin
LOCAL_MODULE_STEM := shared_font.bin
LOCAL_MODULE_PATH := $(TARGET_OUT_ETC)/pocket-native
LOCAL_NOTICE_FILE := $(LOCAL_PATH)/font/NOTICE.txt
include $(BUILD_PREBUILT)

define pocket-native-tool
include $$(CLEAR_VARS)
LOCAL_MODULE := $(1)
LOCAL_MODULE_CLASS := $(2)
LOCAL_MODULE_TAGS := optional
LOCAL_SRC_FILES := toolchain/$(3)
LOCAL_MODULE_STEM := $(notdir $(3))
LOCAL_MODULE_PATH := $$(TARGET_OUT_EXECUTABLES)/pocket-native/$(patsubst %/,%,$(dir $(3)))
LOCAL_MULTILIB := 64
LOCAL_STRIP_MODULE := false
# These prebuilts use private sibling libraries and the image's Bionic libraries.
LOCAL_CHECK_ELF_FILES := false
LOCAL_NOTICE_FILE := $$(LOCAL_PATH)/toolchain/NOTICE.txt
include $$(BUILD_PREBUILT)
endef

$(eval $(call pocket-native-tool,PocketNativeRecompiler,EXECUTABLES,3dsrecomp))
$(eval $(call pocket-native-tool,PocketNativeClang,EXECUTABLES,clang))
$(eval $(call pocket-native-tool,PocketNativeLld,EXECUTABLES,ld.lld))
$(eval $(call pocket-native-tool,PocketNativeLlvmLib,ETC,lib/libLLVM.so))
$(eval $(call pocket-native-tool,PocketNativeClangLib,ETC,lib/libclang-cpp.so))
$(eval $(call pocket-native-tool,PocketNativeCxxLib,ETC,lib/libc++_shared.so))
$(eval $(call pocket-native-tool,PocketNativeFfiLib,ETC,lib/libffi.so))
$(eval $(call pocket-native-tool,PocketNativeZstdLib,ETC,lib/libzstd.so.1))
$(eval $(call pocket-native-tool,PocketNativeStdint,ETC,resource/include/stdint.h))
pocket-native-tool :=
