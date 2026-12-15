LOCAL_PATH := $(call my-dir)

# These are glibc guest files. Keep them out of the Android linker namespace
# and copy the upstream binaries byte for byte.
define andr36oid-pmn-panvk-file
include $$(CLEAR_VARS)
LOCAL_MODULE := andr36oid-pmn-panvk-$(subst /,-,$(1))
LOCAL_MODULE_CLASS := ETC
LOCAL_MODULE_TAGS := optional
LOCAL_MODULE_RELATIVE_PATH := andr36oid-pmn/panvk$(if $(filter licenses/%,$(1)),/licenses)
LOCAL_MODULE_STEM := $(notdir $(1))
LOCAL_SRC_FILES := $(1)
LOCAL_NOTICE_FILE := $(if $(2),$$(LOCAL_PATH)/$(2))
include $$(BUILD_PREBUILT)
endef

$(eval $(call andr36oid-pmn-panvk-file,libvulkan_panfrost.so,licenses/Mesa.txt))
$(eval $(call andr36oid-pmn-panvk-file,panfrost.json,licenses/Mesa.txt))
$(eval $(call andr36oid-pmn-panvk-file,libvulkan.so.1,licenses/Vulkan-loader.txt))
$(eval $(call andr36oid-pmn-panvk-file,libSDL2-2.0.so.0,licenses/SDL.txt))
$(eval $(call andr36oid-pmn-panvk-file,vulkaninfo,licenses/Vulkan-tools.txt))
$(eval $(call andr36oid-pmn-panvk-file,vk-display-info))

andr36oid_pmn_panvk_licenses := \
    Apache-2.0.txt Mesa-MIT.txt Mesa.txt SDL.txt Vulkan-loader.txt Vulkan-tools.txt
$(foreach f,$(andr36oid_pmn_panvk_licenses), \
    $(eval $(call andr36oid-pmn-panvk-file,licenses/$(f),licenses/$(f))))

include $(CLEAR_VARS)
LOCAL_MODULE := andr36oid-pmn-panvk
LOCAL_REQUIRED_MODULES := \
    andr36oid-pmn-panvk-libvulkan_panfrost.so \
    andr36oid-pmn-panvk-panfrost.json \
    andr36oid-pmn-panvk-libvulkan.so.1 \
    andr36oid-pmn-panvk-libSDL2-2.0.so.0 \
    andr36oid-pmn-panvk-vulkaninfo \
    andr36oid-pmn-panvk-vk-display-info \
    $(addprefix andr36oid-pmn-panvk-licenses-,$(andr36oid_pmn_panvk_licenses))
include $(BUILD_PHONY_PACKAGE)
