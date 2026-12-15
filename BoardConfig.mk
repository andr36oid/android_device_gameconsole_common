# Primary Arch
TARGET_ARCH := arm64
TARGET_ARCH_VARIANT := armv8-a
TARGET_CPU_ABI := arm64-v8a
TARGET_CPU_VARIANT := cortex-a53
TARGET_CPU_VARIANT_RUNTIME := cortex-a35

# Secondary Arch
TARGET_2ND_ARCH := arm
TARGET_2ND_ARCH_VARIANT := armv8-a
TARGET_2ND_CPU_ABI := armeabi-v7a
TARGET_2ND_CPU_ABI2 := armeabi
TARGET_2ND_CPU_VARIANT := cortex-a53
TARGET_2ND_CPU_VARIANT_RUNTIME :=  cortex-a53

TARGET_BOARD_HARDWARE := rk30board
TARGET_BOARD_PLATFORM := rk3326
TARGET_BOARD_PLATFORM_GPU := mali-tDVx
BOARD_VENDOR_GPU_PLATFORM := bifrost

# Experimental Vulkan, off by default. When true the build switches to gralloc 4
# (hardware/rockchip/libgralloc/bifrost/src), the Rockchip Android 12 Mali-G31
# g7p1 blobs in mali/g7p1, which have the Vulkan driver, and the matching g7p1
# kbase in the kernel (arch/arm64/configs/gameconsole_vulkan.config). The old
# GLES-only blob, gralloc 0 and the g2p0 kbase stay the default.
# To turn it on, set TARGET_GAMECONSOLE_VULKAN := true in lineage_<device>.mk
# before it includes this file, or export it, and also export
# TARGET_RK_GRALLOC_VERSION=4 in the shell before lunch: the Soong-built librga
# and libgralloc_priv read that value from the environment, not from make.
TARGET_GAMECONSOLE_VULKAN ?= false
ifeq ($(TARGET_GAMECONSOLE_VULKAN),true)
ifneq ($(TARGET_RK_GRALLOC_VERSION),4)
$(error TARGET_GAMECONSOLE_VULKAN=true needs TARGET_RK_GRALLOC_VERSION=4 exported in the environment, librga reads it from there)
endif
TARGET_RK_GRALLOC_VERSION := 4
include device/gameconsole/common/gralloc.device.mk
else
ifeq ($(TARGET_RK_GRALLOC_VERSION),4)
$(error TARGET_RK_GRALLOC_VERSION=4 is set in the environment but TARGET_GAMECONSOLE_VULKAN is not true, librga would build for the wrong gralloc)
endif
TARGET_RK_GRALLOC_VERSION := 2
endif

# DRM
BOARD_USE_DRM := true

# Treble
PRODUCT_FULL_TREBLE_OVERRIDE := true
BOARD_VNDK_VERSION := current

# generic wifi
WPA_SUPPLICANT_VERSION := VER_0_8_X
BOARD_WPA_SUPPLICANT_DRIVER := NL80211
BOARD_WPA_SUPPLICANT_PRIVATE_LIB := lib_driver_cmd_nl80211
BOARD_HOSTAPD_DRIVER := NL80211
BOARD_HOSTAPD_PRIVATE_LIB := lib_driver_cmd_nl80211

WIFI_DRIVER             := rtl8812au
BOARD_WIFI_VENDOR       := realtek
BOARD_WLAN_DEVICE 	:= rtl8812au
WIFI_DRIVER_MODULE_PATH := /vendor/lib/modules/8812au.ko
WIFI_DRIVER_MODULE_NAME := 8812au
WIFI_DRIVER_MODULE_ARG  := "ifname=wlan0 if2name=p2p0"


# BT configs
BOARD_HAVE_BLUETOOTH := true
BOARD_HAVE_BLUETOOTH_LINUX := true
BOARD_BLUETOOTH_BDROID_BUILDCFG_INCLUDE_DIR := device/gameconsole/common/bluetooth

TARGET_NO_BOOTLOADER := true
TARGET_NO_KERNEL := false
BUILD_EMULATOR := false

# Boot like an Android device: U-Boot loads Image, a first-stage ramdisk and the
# DTB (see the device boot.ini-android). The ramdisk's init mounts /system and
# /vendor by partition name and switches root into /system, so a GSI flashed to
# the system partition boots on our ramdisk and /vendor.
BOARD_BUILD_SYSTEM_ROOT_IMAGE := false
BOARD_USES_RECOVERY_AS_BOOT := false
# gzip ramdisk, the kernel has CONFIG_RD_GZIP
BOARD_RAMDISK_USE_LZ4 := false

TARGET_KERNEL_SOURCE := kernel/gameconsole/r36s
TARGET_KERNEL_ARCH := arm64
ifeq ($(TARGET_GAMECONSOLE_VULKAN),true)
# The g7p1 Mali blobs need the g7p1 kbase, this fragment selects it
TARGET_KERNEL_ADDITIONAL_CONFIG := gameconsole_vulkan.config
ifeq ($(wildcard $(TARGET_KERNEL_SOURCE)/arch/arm64/configs/$(TARGET_KERNEL_ADDITIONAL_CONFIG)),)
$(error TARGET_GAMECONSOLE_VULKAN=true needs the kernel branch with the g7p1 Mali kbase ($(TARGET_KERNEL_ADDITIONAL_CONFIG) is missing))
endif
endif
TARGET_KERNEL_CLANG_COMPILE := false
BOARD_KERNEL_IMAGE_NAME = Image
TARGET_KERNEL_CROSS_COMPILE_PREFIX := /opt/toolchains/gcc-linaro-6.3.1-2017.05-x86_64_aarch64-linux-gnu/bin/aarch64-linux-gnu-
# The kernel's version line names the project server, not the build machine:
# "Linux version ... (kenny@andr36oid-server)"
TARGET_KERNEL_ADDITIONAL_FLAGS += KBUILD_BUILD_USER=kenny KBUILD_BUILD_HOST=andr36oid-server
# An empty LOCALVERSION keeps the kernel from adding "+" for a tree with commits on top
# of its tag, so the version ends in the defconfig's -rk3326-andr36oid-itskenny0
TARGET_KERNEL_ADDITIONAL_FLAGS += LOCALVERSION=

#BOARD_KERNEL_PAGESIZE := 4096
#BOARD_KERNEL_BASE 	:= 0x10000000
#BOARD_KERNEL_OFFSET 	:= 0x00008000
#BOARD_RAMDISK_OFFSET 	:= 0x01000000
#BOARD_KERNEL_TAGS_OFFSET := 0x00000100


#TARGET_USES_UNCOMPRESSED_KERNEL := true
#BOARD_DTB_OFFSET 	:= 0x01f00000
#BOARD_KERNEL_CMDLINE 	:= root=/dev/mmcblk0p2 skip_initramfs rootfstype=ext4 rootwait init=/init fbcon=rotate:3 consoleblank=0
#TARGET_PREBUILT_KERNEL := device/gameconsole/common/kernel/Image
#TARGET_PREBUILT_DTB := device/gameconsole/odroidgo2/kernel/rk3326-odroidgo2-linux-v11.dtb
#BOARD_BOOTIMG_HEADER_VERSION := 1
#BOARD_HEADER_SIZE := 1580
#BOARD_RECOVERY_MKBOOTIMG_ARGS := --header_version 1
#BOARD_MKBOOTIMG_ARGS := --ramdisk_offset $(BOARD_RAMDISK_OFFSET)
#BOARD_MKBOOTIMG_ARGS += --tags_offset $(BOARD_KERNEL_TAGS_OFFSET)
#BOARD_MKBOOTIMG_ARGS += --header_version $(BOARD_BOOTIMG_HEADER_VERSION)

BOARD_USES_ALSA_AUDIO := true
BOARD_SUPPORTS_SOUND_TRIGGER := false

TARGET_USES_HWC2 		:= true
USE_OPENGL_RENDERER 		:= true
TARGET_SCREEN_DENSITY 		?= 140

# Vulkan
BOARD_INSTALL_VULKAN := true

BOARD_OVERRIDE_RS_CPU_VARIANT_32 := cortex-a35
BOARD_OVERRIDE_RS_CPU_VARIANT_64 := cortex-a35

# Camera
USE_CAMERA_STUB := false

BOARD_FLASH_BLOCK_SIZE := 4096
BOARD_SYSTEMIMAGE_PARTITION_SIZE ?= 2320702017 # 2427M
BOARD_SYSTEMIMAGE_FILE_SYSTEM_TYPE := ext4

# Treble vendor partition, survives a GSI flash. The image is sized from its
# contents plus 32M free (PRODUCT_USE_DYNAMIC_PARTITION_SIZE in device.mk), the
# device mkimg.sh checks it fits the 160M partition. A fixed size would fail the
# build, which counts recovery.img against the vendor size.
TARGET_COPY_OUT_VENDOR := vendor
BOARD_VENDORIMAGE_PARTITION_RESERVED_SIZE := 33554432 # 32M
ifeq ($(TARGET_GAMECONSOLE_VULKAN),true)
# The g7p1 blobs and gralloc 4 add about 38M, so the image (about 167M used
# plus the reserve) may exceed 160M. This is a staging filesystem: mkimg must
# fit the selected filesystem inside the frozen 160M partition or fail.
BOARD_VENDORIMAGE_PARTITION_RESERVED_SIZE := 16777216 # 16M
endif
BOARD_VENDORIMAGE_FILE_SYSTEM_TYPE := ext4
# Creates the /metadata mount point, Magisk keeps its early data there
BOARD_USES_METADATA_PARTITION := true

BOARD_USERDATAIMAGE_PARTITION_SIZE ?= 134217728 # 128M
TARGET_USERIMAGES_USE_EXT4 := true
TARGET_USERIMAGES_USE_F2FS := true
TARGET_USERIMAGES_SPARSE_EXT_DISABLED := true

# No verified boot: U-Boot boots the SD card through boot.ini, there is no vbmeta
# and no dm-verity, and no avb/verify flags in the fstab, so it never blocks a
# boot or a GSI flash.
BOARD_AVB_ENABLE := false

# Recovery
TARGET_NO_RECOVERY := false
# Recovery runs on the kernel Android uses (boot.ini loads BOOT/ramdisk-recovery.uimg
# with it) and picks its fstab at start like Android: the SD card's, or with
# androidboot.fstab_suffix=emmc or emmcsd the eMMC install's (init.recovery.common.rc)
TARGET_RECOVERY_FSTAB    := device/gameconsole/common/fstab.rk30board
BOARD_RECOVERYIMAGE_PARTITION_SIZE := $(shell echo $$((200*1024*1024))) # 200M
BOARD_BOOTIMAGE_PARTITION_SIZE := 67108864
TARGET_RECOVERY_PIXEL_FORMAT := BGRA_8888
TARGET_RECOVERY_DENSITY ?= mdpi
# No TARGET_RECOVERY_DEFAULT_ROTATION: it would fix ro.minui.default_rotation for
# every console, init.recovery.common.rc sets it for the panels mounted sideways
TARGET_RECOVERY_UI_SCREEN_WIDTH ?= 480

ifneq ($(TARGET_NO_RECOVERY),true)
PRODUCT_COPY_FILES += \
	device/gameconsole/common/init.recovery.common.rc:recovery/root/init.recovery.rk30board.rc \
	device/gameconsole/common/fstab.emmcguard:recovery/root/system/etc/recovery.fstab.emmcguard \
	device/gameconsole/common/fstab.emmc:recovery/root/system/etc/recovery.fstab.emmc \
	device/gameconsole/common/fstab.emmcsd:recovery/root/system/etc/recovery.fstab.emmcsd \
	device/gameconsole/common/emmcinstall/prebuilt/andr36oid-datacard:recovery/root/system/bin/andr36oid-datacard \
	device/gameconsole/common/emmcinstall/prebuilt/andr36oid-emmcinstall:recovery/root/system/bin/andr36oid-emmcinstall
endif

BOARD_CACHEIMAGE_PARTITION_SIZE := 100663296
BOARD_CACHEIMAGE_FILE_SYSTEM_TYPE := ext4

# Ship app odex as well as the boot image/system server, including eng builds.
# Linux is required by the host dex2oat tool, as in build/make/core/board_config.mk.
ifeq ($(HOST_OS),linux)
WITH_DEXPREOPT := true
WITH_DEXPREOPT_BOOT_IMG_AND_SYSTEM_SERVER_ONLY := false
endif

# APEX (retained for downstream build variants).
DEXPREOPT_GENERATE_APEX_IMAGE := true

# HIDL
DEVICE_MANIFEST_FILE := device/gameconsole/common/manifest.xml
DEVICE_MATRIX_FILE := device/gameconsole/common/compatibility_matrix.xml

# Sepolicy
#BOARD_SEPOLICY_DIRS := $(DEVICE_PATH)/sepolicy
#SELINUX_IGNORE_NEVERALLOWS := true

# Labels for our own vendor services (the rest of sepolicy/ is not used)
BOARD_VENDOR_SEPOLICY_DIRS += device/gameconsole/common/sepolicy-vendor
BOARD_PLAT_PRIVATE_SEPOLICY_DIR += device/gameconsole/common/sepolicy-usb
BOARD_PLAT_PRIVATE_SEPOLICY_DIR += device/gameconsole/common/sepolicy-pmn
TARGET_FS_CONFIG_GEN += device/gameconsole/common/PortMaster/native/panvk/config.fs
TARGET_FS_CONFIG_GEN += device/gameconsole/common/gnu/config.fs

#Config omx to support codec type.
BOARD_SUPPORT_VP9 := true
BOARD_SUPPORT_VP6 := true
BOARD_SUPPORT_HEVC := true
BOARD_SUPPORT_VP8_ENC := true
BOARD_SUPPORT_HEVC_ENC := true
ALLOW_MISSING_DEPENDENCIES=true

# Boot animation (built in bootanimation/Android.mk)
TARGET_BOOTANIMATION = $(TARGET_OUT_INTERMEDIATES)/ANDR36OID_BOOTANIMATION/bootanimation.zip
