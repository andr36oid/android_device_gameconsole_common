# Copyright (C) 2016 The CyanogenMod Project
# Copyright (C) 2017-2019 The LineageOS Project
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

#
# This file sets variables that control the way modules are built
# thorughout the system. It should not be used to conditionally
# disable makefiles (the proper mechanism to control what gets
# included in a build is to use PRODUCT_PACKAGES in a product
# definition file).
#
# Default language English (UK). ro.product.locale is the first entry of
# PRODUCT_LOCALES; set before any inherit so it comes ahead of full_base's en_US.
PRODUCT_LOCALES := en_GB
# Uyghur: Android translates it, but languages_default.mk leaves it out, and the product locales go to aapt2 as -c,
# which strips values-ug from every app (Settings included). Our apps and the launcher are translated too.
PRODUCT_LOCALES += ug_CN

# Users can enable the startup sound in Sound settings.
PRODUCT_SYSTEM_DEFAULT_PROPERTIES += persist.sys.bootanim.play_sound=0

# Faster Linux switch (owner pick 2026-12-13): keep the subsystem's mounts staged while Android is idle.
# Ultra: entry 25.5 s cold -> 13.0 s warm, no measurable memory cost; a choice in Subsystem settings stays.
PRODUCT_SYSTEM_DEFAULT_PROPERTIES += persist.andr36oid.subsystem.prestage=1
# Bounded vdc waits and no optional post-clean-unmount fsck on user power-off.
PRODUCT_SYSTEM_DEFAULT_PROPERTIES += ro.andr36oid.shutdown_budget=1

# Experimental, fresh cards only. Validate every kernel in the declared image
# set before compiling a system which can request a compression-feature format.
ANDR36OID_USERDATA_COMPRESSION ?= off
ifeq ($(ANDR36OID_USERDATA_COMPRESSION),lz4)
ifeq ($(strip $(ANDR36OID_KERNEL_SET)),)
$(error Compressed userdata requires ANDR36OID_KERNEL_SET JSON with every image-set kernel)
endif
_a36_f2fs_gate := $(shell python3 device/gameconsole/r36s/tools/check-userdata-compression.py "$(ANDR36OID_KERNEL_SET)" >/dev/null && echo PASS)
ifneq ($(_a36_f2fs_gate),PASS)
$(error Refusing compressed userdata: every image-set kernel must carry the hash-bound f2fs_compression=lz4 marker)
endif
PRODUCT_SYSTEM_DEFAULT_PROPERTIES += ro.andr36oid.userdata_compression=lz4
PRODUCT_PACKAGES += andr36oid-userdata-compression
else ifneq ($(ANDR36OID_USERDATA_COMPRESSION),off)
$(error ANDR36OID_USERDATA_COMPRESSION must be off or lz4)
endif

# Inherit from those products. Most specific first.
# Set TARGET_GAMECONSOLE_ZYGOTE64_ONLY := true in lineage_<device>.mk to drop
# the 32-bit zygote. Saves one full zygote (preloaded classes/resources) but
# apps shipping only 32-bit native libs will no longer start.
ifeq ($(TARGET_GAMECONSOLE_ZYGOTE64_ONLY),true)
$(call inherit-product, $(SRC_TARGET_DIR)/product/core_64_bit_only.mk)
else
$(call inherit-product, $(SRC_TARGET_DIR)/product/core_64_bit.mk)
endif
$(call inherit-product, $(SRC_TARGET_DIR)/product/full_base.mk)

# Device was launched with M
$(call inherit-product, $(SRC_TARGET_DIR)/product/product_launched_with_m.mk)

# Enable Scoped Storage related
$(call inherit-product, $(SRC_TARGET_DIR)/product/emulated_storage.mk)

# Enable userspace reboot
$(call inherit-product, $(SRC_TARGET_DIR)/product/userspace_reboot.mk)

# Our overlays (overlay-wallpaper: black default wallpaper). Product overlays, as
# those beat device overlays, and set before inheriting Lineage so they come ahead
# of vendor/lineage/overlay/common: as device overlays, every key Lineage also sets
# was silently Lineage's. Check with overlay-tools/overlay-audit.py.
PRODUCT_PACKAGE_OVERLAYS += \
	device/gameconsole/common/overlay-wallpaper \
	device/gameconsole/common/overlay \
	device/gameconsole/common/overlay-lineage

# Inherit some common Lineage stuff.
$(call inherit-product, vendor/lineage/config/common_mini_tablet_wifionly.mk)

# Vendor security patch level
VENDOR_SECURITY_PATCH := $(PLATFORM_SECURITY_PATCH)

PRODUCT_CHARACTERISTICS := tablet

PRODUCT_BUILD_PROP_OVERRIDES += BUILD_UTC_DATE=0

PRODUCT_PROPERTY_OVERRIDES := \
    	ro.carrier=wifi-only


# AAPT
PRODUCT_AAPT_CONFIG := normal
# Every console runs at ro.sf.lcd_density 178 (r36s BoardConfig), where Android picks
# mdpi pictures anyway. Keep only those in platform-built APKs (about 16 MB less).
# Larger "Display size" steps (198+) scale mdpi up instead of using hdpi.
PRODUCT_AAPT_PREF_CONFIG := mdpi
PRODUCT_AAPT_PREBUILT_DPI := normal ldpi mdpi hdpi xhdpi

# Soong namespaces
PRODUCT_SOONG_NAMESPACES := device/gameconsole/common packages/apps/Bluetooth packages/apps/RemoteControl

# 4 apps in the background
PRODUCT_PROPERTY_OVERRIDES += \
	ro.config.max_starting_bg=4 

# dalvik.vm.heapgrowthlimit and heapsize depend on the RAM size: set on early-init in
# init.rk30board.rc (andr36oid-memprofile.sh), 128m/256m on 1 GB.
PRODUCT_PROPERTY_OVERRIDES += \
    	dalvik.vm.heapstartsize=8m \
    	dalvik.vm.heaptargetutilization=0.75 \
    	dalvik.vm.heapminfree=512k \
    	dalvik.vm.heapmaxfree=2m

PRODUCT_COPY_FILES += \
    	$(LOCAL_PATH)/memprofile/andr36oid-memprofile.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-memprofile.sh

# Reduces GC frequency of foreground apps by 50%
PRODUCT_PROPERTY_OVERRIDES += \
    	dalvik.vm.foreground-heap-growth-multiplier=2.0

# Size images without a fixed partition size (vendor) from their contents
PRODUCT_USE_DYNAMIC_PARTITION_SIZE := true

PRODUCT_COPY_FILES += \
    $(LOCAL_PATH)/power/andr36oid-boot-sleep-check.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-boot-sleep-check.sh \
    	$(LOCAL_PATH)/fstab.rk30board:$(TARGET_COPY_OUT_RAMDISK)/fstab.rk30board \
    	$(LOCAL_PATH)/fstab.rk30board:$(TARGET_COPY_OUT_ROOT)/fstab.rk30board \
    	$(LOCAL_PATH)/fstab.rk30board:$(TARGET_COPY_OUT_VENDOR)/fstab.rk30board \
    	$(LOCAL_PATH)/fstab.rk30board:$(TARGET_COPY_OUT_VENDOR)/etc/fstab.rk30board \
        $(LOCAL_PATH)/fstab.emmcguard:$(TARGET_COPY_OUT_RAMDISK)/fstab.emmcguard \
        $(LOCAL_PATH)/fstab.emmcguard:$(TARGET_COPY_OUT_ROOT)/fstab.emmcguard \
        $(LOCAL_PATH)/fstab.emmcguard:$(TARGET_COPY_OUT_VENDOR)/fstab.emmcguard \
        $(LOCAL_PATH)/fstab.emmcguard:$(TARGET_COPY_OUT_VENDOR)/etc/fstab.emmcguard \
    	$(LOCAL_PATH)/fstab.emmc:$(TARGET_COPY_OUT_RAMDISK)/fstab.emmc \
    	$(LOCAL_PATH)/fstab.emmc:$(TARGET_COPY_OUT_ROOT)/fstab.emmc \
    	$(LOCAL_PATH)/fstab.emmc:$(TARGET_COPY_OUT_VENDOR)/fstab.emmc \
    	$(LOCAL_PATH)/fstab.emmc:$(TARGET_COPY_OUT_VENDOR)/etc/fstab.emmc \
    	$(LOCAL_PATH)/fstab.emmcsd:$(TARGET_COPY_OUT_RAMDISK)/fstab.emmcsd \
    	$(LOCAL_PATH)/fstab.emmcsd:$(TARGET_COPY_OUT_ROOT)/fstab.emmcsd \
    	$(LOCAL_PATH)/fstab.emmcsd:$(TARGET_COPY_OUT_VENDOR)/fstab.emmcsd \
    	$(LOCAL_PATH)/fstab.emmcsd:$(TARGET_COPY_OUT_VENDOR)/etc/fstab.emmcsd
    	
PRODUCT_COPY_FILES += \
    	$(LOCAL_PATH)/init.rk30board.rc:$(TARGET_COPY_OUT_VENDOR)/etc/init/hw/init.rk30board.rc \
    	$(LOCAL_PATH)/init.rk30board.usb.rc:$(TARGET_COPY_OUT_VENDOR)/etc/init/hw/init.rk30board.usb.rc

# RTL BLUETOOTH
PRODUCT_COPY_FILES += \
    	$(LOCAL_PATH)/firmware/rtl_bt/rtl8723b_config:$(TARGET_COPY_OUT_VENDOR)/firmware/rtl_bt/rtl8723b_config.bin \
    	$(LOCAL_PATH)/firmware/rtl_bt/rtl8723b_fw:$(TARGET_COPY_OUT_VENDOR)/firmware/rtl_bt/rtl8723b_fw.bin \
    	$(LOCAL_PATH)/firmware/rtl_bt/rtl8761a_config:$(TARGET_COPY_OUT_VENDOR)/firmware/rtl_bt/rtl8761a_config.bin \
    	$(LOCAL_PATH)/firmware/rtl_bt/rtl8761a_fw:$(TARGET_COPY_OUT_VENDOR)/firmware/rtl_bt/rtl8761a_fw.bin \
	$(LOCAL_PATH)/firmware/rtl_bt/rtl8761b_config:$(TARGET_COPY_OUT_VENDOR)/firmware/rtl_bt/rtl8761b_config.bin \
    	$(LOCAL_PATH)/firmware/rtl_bt/rtl8761b_fw:$(TARGET_COPY_OUT_VENDOR)/firmware/rtl_bt/rtl8761b_fw.bin \
    	$(LOCAL_PATH)/firmware/rtl_bt/rtl8821a_config:$(TARGET_COPY_OUT_VENDOR)/firmware/rtl_bt/rtl8821a_config.bin \
    	$(LOCAL_PATH)/firmware/rtl_bt/rtl8821a_fw:$(TARGET_COPY_OUT_VENDOR)/firmware/rtl_bt/rtl8821a_fw.bin \
    	$(LOCAL_PATH)/firmware/rtl_bt/rtl8821c_config:$(TARGET_COPY_OUT_VENDOR)/firmware/rtl_bt/rtl8821c_config.bin \
     	$(LOCAL_PATH)/firmware/rtl_bt/rtl8821c_fw:$(TARGET_COPY_OUT_VENDOR)/firmware/rtl_bt/rtl8821c_fw.bin \

# Mediatek Wifi
PRODUCT_COPY_FILES += \
    	$(LOCAL_PATH)/firmware/mediatek/mt7601u.bin:$(TARGET_COPY_OUT_VENDOR)/firmware/mt7601u.bin \
    	$(LOCAL_PATH)/firmware/mediatek/mt7610e.bin:$(TARGET_COPY_OUT_VENDOR)/firmware/mediatek/mt7610e.bin \
    	$(LOCAL_PATH)/firmware/mediatek/mt7610u.bin:$(TARGET_COPY_OUT_VENDOR)/firmware/mediatek/mt7610u.bin \
    	$(LOCAL_PATH)/firmware/mediatek/mt7650.bin:$(TARGET_COPY_OUT_VENDOR)/firmware/mt7650.bin \
	$(LOCAL_PATH)/firmware/mediatek/mt7662.bin:$(TARGET_COPY_OUT_VENDOR)/firmware/mt7662.bin \
    	$(LOCAL_PATH)/firmware/mediatek/mt7662_rom_patch.bin:$(TARGET_COPY_OUT_VENDOR)/firmware/mt7662_rom_patch.bin \
    	$(LOCAL_PATH)/firmware/mediatek/mt7662u.bin:$(TARGET_COPY_OUT_VENDOR)/firmware/mediatek/mt7662u.bin \
    	$(LOCAL_PATH)/firmware/mediatek/mt7662u_rom_patch.bin:$(TARGET_COPY_OUT_VENDOR)/firmware/mediatek/mt7662u_rom_patch.bin 

# Ralink Wifi
PRODUCT_COPY_FILES += \
    	$(LOCAL_PATH)/firmware/ralink/rt73.bin:$(TARGET_COPY_OUT_VENDOR)/firmware/rt73.bin \
    	$(LOCAL_PATH)/firmware/ralink/rt2561.bin:$(TARGET_COPY_OUT_VENDOR)/firmware/rt2561.bin \
    	$(LOCAL_PATH)/firmware/ralink/rt2561s.bin:$(TARGET_COPY_OUT_VENDOR)/firmware/rt2561s.bin \
    	$(LOCAL_PATH)/firmware/ralink/rt2661.bin:$(TARGET_COPY_OUT_VENDOR)/firmware/rt2661.bin \
	$(LOCAL_PATH)/firmware/ralink/rt2860.bin:$(TARGET_COPY_OUT_VENDOR)/firmware/rt2860.bin \
    	$(LOCAL_PATH)/firmware/ralink/rt2870.bin:$(TARGET_COPY_OUT_VENDOR)/firmware/rt2870.bin \
    	$(LOCAL_PATH)/firmware/ralink/rt3071.bin:$(TARGET_COPY_OUT_VENDOR)/firmware/rt3071.bin \
    	$(LOCAL_PATH)/firmware/ralink/rt3290.bin:$(TARGET_COPY_OUT_VENDOR)/firmware/rt3290.bin

	    	    	    	    	    	
# The /vendor copy is the one left when a GSI replaces /system
PRODUCT_COPY_FILES += \
    	$(LOCAL_PATH)/ueventd.rk30board.rc:$(TARGET_COPY_OUT_ROOT)/ueventd.rk30board.rc \
    	$(LOCAL_PATH)/ueventd.rk30board.rc:$(TARGET_COPY_OUT_VENDOR)/ueventd.rc

# Permissions
PRODUCT_COPY_FILES += \
    frameworks/native/data/etc/handheld_core_hardware.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/handheld_core_hardware.xml \
    	frameworks/native/data/etc/android.hardware.screen.landscape.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/android.hardware.screen.landscape.xml \
        frameworks/native/data/etc/android.software.cts.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/android.software.cts.xml \
	frameworks/native/data/etc/android.hardware.audio.low_latency.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/android.hardware.audio.low_latency.xml \
    	frameworks/native/data/etc/android.hardware.audio.pro.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/android.hardware.audio.pro.xml \
    frameworks/native/data/etc/android.software.autofill.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/android.software.autofill.xml \
    frameworks/native/data/etc/android.hardware.opengles.aep.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/android.hardware.opengles.aep.xml \
    frameworks/native/data/etc/android.hardware.location.gps.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/android.hardware.location.gps.xml \
    frameworks/native/data/etc/android.hardware.gamepad.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/android.hardware.gamepad.xml \
    frameworks/native/data/etc/android.software.midi.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/android.software.midi.xml \
    frameworks/native/data/etc/android.software.sip.voip.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/android.software.sip.voip.xml \
        frameworks/native/data/etc/android.hardware.faketouch.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/android.hardware.faketouch.xml \
        frameworks/native/data/etc/android.hardware.usb.host.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/android.hardware.usb.host.xml \
        frameworks/native/data/etc/android.hardware.usb.accessory.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/android.hardware.usb.accessory.xml \
    	frameworks/native/data/etc/android.hardware.ethernet.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/android.hardware.ethernet.xml \
    frameworks/native/data/etc/android.software.freeform_window_management.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/android.software.freeform_window_management.xml \

PRODUCT_COPY_FILES += \
    	$(LOCAL_PATH)/bluetooth/bd_addr.txt:$(TARGET_COPY_OUT_VENDOR)/etc/bt/bd_addr.txt \
    	$(LOCAL_PATH)/configs/media/external_camera_config.xml:$(TARGET_COPY_OUT_VENDOR)/etc/external_camera_config.xml \
    	$(LOCAL_PATH)/configs/media/media_profiles.xml:$(TARGET_COPY_OUT_VENDOR)/etc/media_profiles_V1_0.xml \
    	$(LOCAL_PATH)/configs/media/media_codecs_performance_rk3326.xml:$(TARGET_COPY_OUT_VENDOR)/etc/media_codecs_performance.xml \
    	$(LOCAL_PATH)/configs/media/media_codecs_rk3326.xml:$(TARGET_COPY_OUT_VENDOR)/etc/media_codecs.xml \

# Copy media codecs config file
PRODUCT_COPY_FILES += \
	$(LOCAL_PATH)/configs/audio/mixer_paths.xml:$(TARGET_COPY_OUT_VENDOR)/etc/mixer_paths.xml \
    	$(LOCAL_PATH)/configs/audio/audio_policy_configuration.xml:$(TARGET_COPY_OUT_SYSTEM)/etc/audio_policy_configuration.xml \
    	$(LOCAL_PATH)/configs/audio/audio_policy_configuration.xml:$(TARGET_COPY_OUT_VENDOR)/etc/audio_policy_configuration.xml \
    	$(LOCAL_PATH)/configs/audio/audio_policy_configuration.xml:$(TARGET_COPY_OUT_VENDOR)/etc/audio/audio_policy_configuration.xml \
    	frameworks/av/media/libstagefright/data/media_codecs_google_telephony.xml:$(TARGET_COPY_OUT_VENDOR)/etc/media_codecs_google_telephony.xml \
	frameworks/av/media/libeffects/data/audio_effects.xml:$(TARGET_COPY_OUT_VENDOR)/etc/audio_effects.xml \
    	frameworks/av/media/libstagefright/data/media_codecs_google_c2.xml:$(TARGET_COPY_OUT_SYSTEM)/etc/media_codecs_google_c2.xml \
    	frameworks/av/media/libstagefright/data/media_codecs_google_c2_audio.xml:$(TARGET_COPY_OUT_SYSTEM)/etc/media_codecs_google_c2_audio.xml \
    	frameworks/av/media/libstagefright/data/media_codecs_google_c2_video.xml:$(TARGET_COPY_OUT_SYSTEM)/etc/media_codecs_google_c2_video.xml \
	frameworks/av/media/libstagefright/data/media_codecs_google_audio.xml:$(TARGET_COPY_OUT_VENDOR)/etc/media_codecs_google_audio.xml \
    	frameworks/av/media/libstagefright/data/media_codecs_google_video.xml:$(TARGET_COPY_OUT_VENDOR)/etc/media_codecs_google_video.xml

# Clock after an empty battery: back to the last good time instead of the build date,
# and the system time written to the RTC at shutdown (clock/andr36oid-clock.sh)
PRODUCT_PACKAGES += \
	andr36oid-clock

# The hotspot keeps the real Wi-Fi MAC, so the console keeps its address afterwards (overlay-rro/WifiOverlay)
PRODUCT_PACKAGES += \
	andr36oidWifiOverlay

# First start on a fresh card: userdata and EASYROMS are added by Android itself
# (firstresize/andr36oid-firstresize.sh), no resizer kernel and no restart
PRODUCT_PACKAGES += \
	andr36oid-firstresize

# The boot/data disk's EASYROMS identity, shared by the setup and Settings helpers
PRODUCT_PACKAGES += \
	andr36oid-easyroms

# No I/O scheduler on the eMMC parts Android does not run from (mmcidle/)
PRODUCT_PACKAGES += \
	andr36oid-mmc-idle

# USB drive's root helper lends unmounted storage to the computer
PRODUCT_PACKAGES += \
	andr36oid-controller \
	andr36oid-usb-drive

# andr36oid Subsystem for dArkOSen: run a user-supplied dArkOSen image's
# EmulationStation / ports / PortMaster on the real GPU via a framework-down
# display handoff. SubsystemBridge is the Daijisho->root bridge (sets the
# trigger properties); the broker (/system/etc) does the handoff + loop-mount;
# the .rc starts the broker as root on the property trigger.
PRODUCT_PACKAGES += \
	SubsystemBridge \
	mkfs.erofs \
	fsck.erofs \
	andr36oid-erofs-support \
	andr36oid-direct \
	andr36oid-wifi-start \
	toybox_andr36oid \
	toolbox_andr36oid \
	awk_andr36oid
PRODUCT_COPY_FILES += \
	$(LOCAL_PATH)/PortMaster/broker/andr36oid-boot.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-boot.sh \
	$(LOCAL_PATH)/PortMaster/broker/andr36oid-attempts.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-attempts.sh \
	$(LOCAL_PATH)/PortMaster/broker/andr36oid-direct.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-direct.sh \
	$(LOCAL_PATH)/PortMaster/broker/andr36oid-direct-quick.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-direct-quick.sh \
	$(LOCAL_PATH)/boot-ramoc/andr36oid-boot-ramoc.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-boot-ramoc.sh \
	$(LOCAL_PATH)/readahead/andr36oid-readahead.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-readahead.sh \
	$(LOCAL_PATH)/readahead/andr36oid-readahead.list:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-readahead.list \
	$(LOCAL_PATH)/PortMaster/broker/andr36oid-direct-graphics.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-direct-graphics.sh \
	$(LOCAL_PATH)/PortMaster/broker/andr36oid-direct-early.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-direct-early.sh \
	$(LOCAL_PATH)/PortMaster/broker/andr36oid-boot-key.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-boot-key.sh \
	$(LOCAL_PATH)/PortMaster/broker/andr36oid-boot-trim.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-boot-trim.sh \
	$(LOCAL_PATH)/PortMaster/broker/andr36oid-prepared.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-prepared.sh \
	$(LOCAL_PATH)/PortMaster/broker/andr36oid-release.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-release.sh \
	$(LOCAL_PATH)/PortMaster/broker/andr36oid-update.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-update.sh \
	$(LOCAL_PATH)/PortMaster/broker/andr36oid-images.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-images.sh \
	$(LOCAL_PATH)/PortMaster/broker/andr36oid-containers.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-containers.sh \
	$(LOCAL_PATH)/PortMaster/broker/andr36oid-container-remove.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-container-remove.sh \
	$(LOCAL_PATH)/PortMaster/broker/andr36oid-guest.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-guest.sh \
	$(LOCAL_PATH)/PortMaster/broker/andr36oid-mustardos.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-mustardos.sh \
	$(LOCAL_PATH)/PortMaster/broker/andr36oid-subsystem.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-subsystem.sh \
	$(LOCAL_PATH)/PortMaster/broker/andr36oid-levels.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-levels.sh \
	$(LOCAL_PATH)/PortMaster/subsystem/andr36oid-subsystem.rc:$(TARGET_COPY_OUT_VENDOR)/etc/init/andr36oid-subsystem.rc \
	$(LOCAL_PATH)/PortMaster/subsystem/input/retroarch/GO-Super-Gamepad.cfg:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-retroarch-GO-Super-Gamepad.cfg \
	$(LOCAL_PATH)/PortMaster/subsystem/splash/prebuilt/andr36oid-loading.pack:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-splash.raw \
	$(LOCAL_PATH)/PortMaster/subsystem/shutdown/andr36oid-shutdownanimation.zip:$(TARGET_COPY_OUT_SYSTEM)/media/shutdownanimation.zip

# Accepted KMS/loading splash is on by default; a persisted 0 remains an opt-out.
PRODUCT_PRODUCT_PROPERTIES += persist.andr36oid.subsystem.kms_splash=1

# Native PortMaster runtime: one port straight from Android, no subsystem boot.
# Files under PortMaster/native are copied from work/portmaster-native/runtime.
# System text face
PRODUCT_PACKAGES += AtkinsonHyperlegibleNext-VF.ttf AtkinsonHyperlegibleNext-Italic-VF.ttf

PRODUCT_PACKAGES += andr36oid-pmn-kms andr36oid-pmn-guard andr36oid-pmn-panvk
PRODUCT_COPY_FILES += \
	$(LOCAL_PATH)/PortMaster/native/andr36oid-pmn.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-pmn/andr36oid-pmn.sh \
	$(LOCAL_PATH)/PortMaster/native/pmn-gpu.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-pmn/pmn-gpu.sh \
	$(LOCAL_PATH)/PortMaster/native/guest/pmn-guest-init.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-pmn/guest/pmn-guest-init.sh \
	$(LOCAL_PATH)/PortMaster/native/guest/selftest.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-pmn/guest/selftest.sh \
	$(LOCAL_PATH)/PortMaster/native/guest/input-selftest.py:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-pmn/guest/input-selftest.py \
	$(LOCAL_PATH)/PortMaster/native/guest/control-fallback.txt:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-pmn/guest/control-fallback.txt \
	$(LOCAL_PATH)/PortMaster/native/guest/shims/sudo:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-pmn/guest/shims/sudo \
	$(LOCAL_PATH)/PortMaster/native/guest/shims/systemctl:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-pmn/guest/shims/systemctl \
	$(LOCAL_PATH)/PortMaster/native/andr36oid-pmn.rc:$(TARGET_COPY_OUT_VENDOR)/etc/init/andr36oid-pmn.rc

# BOOT/hotfix/*.fix.zip, applied before zygote on every start
PRODUCT_PACKAGES += \
	andr36oid-hotfix

# Need AppWidget permission to prevent Launcher[2|3] crashing
PRODUCT_COPY_FILES += \
	frameworks/native/data/etc/android.software.app_widgets.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/android.software.app_widgets.xml

# Public libraries
#PRODUCT_COPY_FILES += \
#    $(LOCAL_PATH)/configs/public.libraries.txt:$(TARGET_COPY_OUT_VENDOR)/etc/public.libraries.txt

# audio policy configuration
USE_XML_AUDIO_POLICY_CONF := 1
PRODUCT_COPY_FILES += \
    	frameworks/av/services/audiopolicy/config/a2dp_in_audio_policy_configuration.xml:$(TARGET_COPY_OUT_VENDOR)/etc/a2dp_in_audio_policy_configuration.xml \
	$(LOCAL_PATH)/configs/audio/audio_policy_volumes.xml:$(TARGET_COPY_OUT_VENDOR)/etc/audio_policy_volumes.xml \
	frameworks/av/services/audiopolicy/config/bluetooth_audio_policy_configuration.xml:$(TARGET_COPY_OUT_VENDOR)/etc/bluetooth_audio_policy_configuration.xml \
	frameworks/av/services/audiopolicy/config/r_submix_audio_policy_configuration.xml:$(TARGET_COPY_OUT_VENDOR)/etc/r_submix_audio_policy_configuration.xml \
	frameworks/av/services/audiopolicy/config/usb_audio_policy_configuration.xml:$(TARGET_COPY_OUT_VENDOR)/etc/usb_audio_policy_configuration.xml \
	frameworks/av/services/audiopolicy/config/default_volume_tables.xml:$(TARGET_COPY_OUT_VENDOR)/etc/default_volume_tables.xml 

# Seccomp
PRODUCT_COPY_FILES += \
	$(LOCAL_PATH)/configs/seccomp/mediaswcodec.policy:$(TARGET_COPY_OUT_VENDOR)/etc/seccomp_policy/mediaswcodec.policy \
    	$(LOCAL_PATH)/configs/seccomp/mediacodec.policy:$(TARGET_COPY_OUT_VENDOR)/etc/seccomp_policy/mediacodec.policy

# Audio HIDL
PRODUCT_PACKAGES += \
    android.hardware.audio.service \
    android.hardware.audio@6.0-impl \
    android.hardware.audio.effect@6.0-impl \
    
# Build default bluetooth a2dp and usb audio HALs
PRODUCT_PACKAGES += \
    	audio.primary.$(TARGET_BOARD_PLATFORM) \
	audio.usb.default \
    	audio.r_submix.default \
    	libaudioroute \
    	libaudio-resampler \
    	tinyplay \
    	tinycap \
    	tinymix \
    	tinypcminfo
    
# Enable AAudio MMAP/NOIRQ data path.
# 1 is AAUDIO_POLICY_NEVER  means only use Legacy path.
# 2 is AAUDIO_POLICY_AUTO   means try MMAP then fallback to Legacy path.
# 3 is AAUDIO_POLICY_ALWAYS means only use MMAP path.
# The web view's starter process (17 MB) waits for the first page that needs it.
PRODUCT_PROPERTY_OVERRIDES += ro.config.webview_zygote_lazy=true

PRODUCT_PROPERTY_OVERRIDES += aaudio.mmap_policy=2
# 1 is AAUDIO_POLICY_NEVER  means only use SHARED mode
# 2 is AAUDIO_POLICY_AUTO   means try EXCLUSIVE then fallback to SHARED mode.
# 3 is AAUDIO_POLICY_ALWAYS means only use EXCLUSIVE mode.
PRODUCT_PROPERTY_OVERRIDES += aaudio.mmap_exclusive_policy=2
    
# Bluetooth HIDL. Bluetooth is a USB dongle: the btusb HAL (bluetooth/btlinux)
# gives up when none is plugged in, and with ro.bluetooth.usb_hotplug the
# framework only turns Bluetooth on while a controller is present and turns
# it back on when one is plugged in.
PRODUCT_PACKAGES += \
        Bluetooth \
    	audio.bluetooth.default \
    	android.hardware.bluetooth.audio@2.0-impl \
    	android.hardware.bluetooth@1.1-service.btusb

PRODUCT_PRODUCT_PROPERTIES += \
	ro.bluetooth.usb_hotplug=true \
	bluetooth.enable_timeout_ms=8000

PRODUCT_COPY_FILES += \
        frameworks/native/data/etc/android.hardware.bluetooth.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/android.hardware.bluetooth.xml \
        frameworks/native/data/etc/android.hardware.bluetooth_le.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/android.hardware.bluetooth_le.xml 

ifeq ($(TARGET_GAMECONSOLE_VULKAN),true)
# Experimental Vulkan from the g7p1 blob (mali/Android.mk). Mali-G31 on this
# driver is not validated for anything higher, so advertise the baseline:
# Vulkan 1.1, hardware level 0, compute level 0.
PRODUCT_COPY_FILES += \
    frameworks/native/data/etc/android.hardware.vulkan.level-0.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/android.hardware.vulkan.level.xml \
    frameworks/native/data/etc/android.hardware.vulkan.version-1_1.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/android.hardware.vulkan.version.xml \
    frameworks/native/data/etc/android.hardware.vulkan.compute-0.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/android.hardware.vulkan.compute.xml

# The loader tries vulkan.<ro.hardware.vulkan>.so, then vulkan.<ro.board.platform>.so
PRODUCT_PROPERTY_OVERRIDES += \
    ro.hardware.vulkan=$(TARGET_BOARD_PLATFORM)

PRODUCT_PACKAGES += \
    vulkan.$(TARGET_BOARD_PLATFORM) \
    libdmabufheap
endif

# Specify OpenGLES version 
PRODUCT_PROPERTY_OVERRIDES += \
    	ro.opengles.version=196610

PRODUCT_PACKAGES += libGLES_mali.so 
PRODUCT_PACKAGES += libGLES_android

PRODUCT_PACKAGES += libwifi-hal-rtl

# Graphics HAL
# define MPP_BUF_TYPE_DRM 1
# define MPP_BUF_TYPE_ION_LEGACY 2
# define MPP_BUF_TYPE_ION_404 3
# define MPP_BUF_TYPE_ION_419 4
# define MPP_BUF_TYPE_DMA_BUF 5
ifeq ($(TARGET_RK_GRALLOC_VERSION),4)
PRODUCT_PROPERTY_OVERRIDES += \
    ro.vendor.mpp_buf_type=1
# Gralloc HAL
PRODUCT_PACKAGES += \
    arm.graphics-ndk_platform \
    android.hardware.graphics.allocator@4.0-impl-$(BOARD_VENDOR_GPU_PLATFORM) \
    android.hardware.graphics.mapper@4.0-impl-$(BOARD_VENDOR_GPU_PLATFORM) \
    android.hardware.graphics.allocator@4.0-service

DEVICE_MANIFEST_FILE += \
    device/gameconsole/common/manifests/android.hardware.graphics.mapper@4.0.xml \
    device/gameconsole/common/manifests/android.hardware.graphics.allocator@4.0.xml
else
PRODUCT_PROPERTY_OVERRIDES += \
    ro.vendor.mpp_buf_type=1
PRODUCT_PACKAGES += \
    gralloc.$(TARGET_BOARD_HARDWARE) \
    android.hardware.graphics.mapper@2.0-impl-2.1 \
    android.hardware.graphics.allocator@2.0-impl \
    android.hardware.graphics.allocator@2.0-service

DEVICE_MANIFEST_FILE += \
    device/gameconsole/common/manifests/android.hardware.graphics.mapper@2.1.xml \
    device/gameconsole/common/manifests/android.hardware.graphics.allocator@2.0.xml
endif

PRODUCT_PACKAGES += \
    rkhelper

# HW Composer
PRODUCT_PACKAGES += \
    hwcomposer.$(TARGET_BOARD_HARDWARE) \
    android.hardware.graphics.composer@2.1-service

# Software Gatekeeper HAL
PRODUCT_PACKAGES += \
    	android.hardware.gatekeeper@1.0-service.software

# No memtrack HAL: memtrack/memtrack_odroidgo2.c had no getMemory, so it only
# ever reported 0 (GL/EGL mtrack 0 in dumpsys meminfo); without it libmemtrack
# reports the same 0.

# No thermal HAL: the mock one reported fixed fake values. ThermalManagerService
# runs without one ("No Thermal HAL service on this device"); our own clock
# and temperature code reads sysfs.

# DRM
PRODUCT_PACKAGES += \
    	android.hardware.drm@1.0-impl \
    	android.hardware.drm@1.0-service-lazy \
    	android.hardware.drm@1.3-service-lazy.clearkey \
        android.hardware.drm@1.3-service-lazy.widevine

PRODUCT_PACKAGES += \
    	android.hardware.keymaster@3.0-impl \
    	android.hardware.keymaster@3.0-service

# Light HIDL
PRODUCT_PACKAGES += \
    	lights.$(TARGET_BOARD_PLATFORM) \
    	android.hardware.light@2.0-service \
    	android.hardware.light@2.0-impl

# Media HIDL
PRODUCT_PACKAGES += \
    	android.hardware.media.omx@1.0-service \
	android.hardware.media.c2@1.0-service
	
# PowerHAL (AIDL). PowerManagerService and SurfaceFlinger connect to AIDL first
# and never open the HIDL one while AIDL is there, and power.default did nothing.
PRODUCT_PACKAGES += \
    	android.hardware.power-service.andr36oid

# RenderScript HIDL
PRODUCT_PACKAGES += \
    	android.hardware.renderscript@1.0-impl

# Health
PRODUCT_PACKAGES += \
	android.hardware.health@2.1-impl \
	android.hardware.health@2.1-service

# USB HIDL
PRODUCT_PACKAGES += \
        android.hardware.usb@1.1-service

#PRODUCT_COPY_FILES += \
#    hardware/rockchip/libgraphicpolicy/graphic_profiles.conf:$(TARGET_COPY_OUT_VENDOR)/etc/graphic/graphic_profiles.conf

# Wi-Fi   
PRODUCT_PACKAGES += \
    android.hardware.wifi.hostapd@1.0-service \
    android.hardware.wifi@1.0-service \

# Add wifi-related packages
PRODUCT_PACKAGES += libwpa_client wpa_supplicant hostapd wificond libwifi-hal
PRODUCT_PROPERTY_OVERRIDES += wifi.interface=wlan0 \
                              wifi.supplicant_scan_interval=180

# Wi-Fi is a USB adapter. libwifi_hal loads its driver when Wi-Fi starts (or
# uses one that is built in / already loaded, renaming its interface to
# wlan0), and system_server starts Wi-Fi when an adapter is plugged in while
# Wi-Fi is switched on (UsbWifiHotplugService).
PRODUCT_PRODUCT_PROPERTIES += \
	ro.wifi.usb_hotplug=true
                              
PRODUCT_COPY_FILES += \
    frameworks/native/data/etc/android.hardware.wifi.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/android.hardware.wifi.xml \
    $(LOCAL_PATH)/configs/permissions/andr36oid.wireless_display.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/andr36oid.wireless_display.xml \
    frameworks/native/data/etc/android.hardware.wifi.direct.xml:$(TARGET_COPY_OUT_VENDOR)/etc/andr36oid/android.hardware.wifi.direct.xml \
    $(LOCAL_PATH)/configs/wifi/wpa_supplicant.conf:$(TARGET_COPY_OUT_VENDOR)/etc/wifi/wpa_supplicant.conf \
    $(LOCAL_PATH)/configs/wifi/wpa_supplicant.conf:$(TARGET_COPY_OUT_VENDOR)/etc/wifi/wpa_supplicant_overlay.conf \
    $(LOCAL_PATH)/configs/wifi/p2p_supplicant.conf:$(TARGET_COPY_OUT_VENDOR)/etc/wifi/p2p_supplicant_overlay.conf \
    $(LOCAL_PATH)/configs/wifi/p2p_supplicant.conf:$(TARGET_COPY_OUT_VENDOR)/etc/wifi/p2p_supplicant.conf

# USB WiFi: VID:PID whitelist and per-driver module chains, generated from
# the kernel build by scripts/android/gen-usb-wifi-list.sh, plus firmware
USB_WIFI_PATH := device/gameconsole/common
# The image wrapper selects the module set as well as this matching ID/load set.
# The normal 4.19 build keeps its default; 5.10 wrappers set this explicitly.
A36_WIFI_KERNEL_LINE ?= 4.19
ifneq ($(A36_WIFI_KERNEL_LINE),4.19)
ifneq ($(A36_WIFI_KERNEL_LINE),5.10)
$(error A36_WIFI_KERNEL_LINE must be 4.19 or 5.10)
endif
endif
PRODUCT_COPY_FILES += \
    $(USB_WIFI_PATH)/configs/wifi/wifi_id_list-$(A36_WIFI_KERNEL_LINE).txt:$(TARGET_COPY_OUT_VENDOR)/etc/wifi_id_list.txt \
    $(foreach f,$(notdir $(wildcard $(USB_WIFI_PATH)/configs/wifi/modprobe.d-$(A36_WIFI_KERNEL_LINE)/*)),\
        $(USB_WIFI_PATH)/configs/wifi/modprobe.d-$(A36_WIFI_KERNEL_LINE)/$(f):$(TARGET_COPY_OUT_VENDOR)/etc/modprobe.d/$(f)) \
    $(foreach f,$(shell cd $(USB_WIFI_PATH)/firmware/usbwifi && find . -type f ! -path './LICENSES/*' ! -name README.md | sed 's|^\./||'),\
        $(USB_WIFI_PATH)/firmware/usbwifi/$(f):$(TARGET_COPY_OUT_VENDOR)/firmware/$(f)) \
    $(LOCAL_PATH)/configs/wifi/RT2870STA.dat:$(TARGET_COPY_OUT_SYSTEM)/etc/Wireless/RT2870STA/RT2870STA.dat

ifeq ($(A36_WIFI_KERNEL_LINE),5.10)
PRODUCT_COPY_FILES += \
    $(USB_WIFI_PATH)/firmware/mediatek/mt7668pr2h.bin:$(TARGET_COPY_OUT_VENDOR)/firmware/mediatek/mt7668pr2h.bin \
    $(USB_WIFI_PATH)/firmware/usbwifi-510/rtw88/rtw8822c_fw.bin:$(TARGET_COPY_OUT_VENDOR)/firmware/rtw88/rtw8822c_fw.bin \
    $(USB_WIFI_PATH)/firmware/usbwifi-510/rtw88/rtw8822c_wow_fw.bin:$(TARGET_COPY_OUT_VENDOR)/firmware/rtw88/rtw8822c_wow_fw.bin
endif

# Optional modules register their USB IDs without delaying Android or a guest.
PRODUCT_COPY_FILES += \
    $(USB_WIFI_PATH)/configs/usb/modules-$(A36_WIFI_KERNEL_LINE).txt:$(TARGET_COPY_OUT_VENDOR)/etc/andr36oid-usb-modules.txt \
    $(USB_WIFI_PATH)/configs/usb/andr36oid-usb-modules.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-usb-modules.sh

# Wi-Fi chip on the SDIO bus (RK915 clones): SDIO id list for libwifi_hal,
# module chain in configs/wifi/modprobe.d/rk915, firmware from Rockchip
PRODUCT_COPY_FILES += \
    $(USB_WIFI_PATH)/configs/wifi/wifi_sdio_id_list.txt:$(TARGET_COPY_OUT_VENDOR)/etc/wifi_sdio_id_list.txt \
    $(USB_WIFI_PATH)/firmware/rk915/rk915_fw.bin:$(TARGET_COPY_OUT_VENDOR)/firmware/rk915_fw.bin \
    $(USB_WIFI_PATH)/firmware/rk915/rk915_patch.bin:$(TARGET_COPY_OUT_VENDOR)/firmware/rk915_patch.bin

# USB Bluetooth firmware (btrtl, ath3k, QCA), see firmware/usbbt/README.md
PRODUCT_COPY_FILES += \
    $(foreach f,$(shell cd $(USB_WIFI_PATH)/firmware/usbbt && find . -type f ! -path './LICENSES/*' ! -name README.md | sed 's|^\./||'),\
        $(USB_WIFI_PATH)/firmware/usbbt/$(f):$(TARGET_COPY_OUT_VENDOR)/firmware/$(f))

# Keyspan firmware for the USB serial modules shipped on both kernel lines.
PRODUCT_COPY_FILES += \
    $(foreach f,$(shell cd $(USB_WIFI_PATH)/firmware/usbserial && find . -type f ! -path './LICENSES/*' ! -name README.md | sed 's|^\./||'),\
        $(USB_WIFI_PATH)/firmware/usbserial/$(f):$(TARGET_COPY_OUT_VENDOR)/firmware/$(f))
	    
# Physical keylayout is selected per kernel image. Public Android scan codes
# remain legacy on both through the capability-gated EventHub layer.
# The 5.10 build wrapper explicitly exports this flag; rollback leaves it unset.
ifeq ($(TARGET_GAMECONSOLE_RG351_NORMALIZED_INPUT),true)
A36_PAD_KEYLAYOUT := $(LOCAL_PATH)/gamepad/Vendor_484b_Product_1100-rg351.kl
else
A36_PAD_KEYLAYOUT := $(LOCAL_PATH)/Vendor_484b_Product_1100.kl
endif

# Copy device kcm
PRODUCT_COPY_FILES += \
        $(A36_PAD_KEYLAYOUT):$(TARGET_COPY_OUT_SYSTEM)/usr/keylayout/Vendor_484b_Product_1100.kl \
        $(LOCAL_PATH)/Vendor_484b_Product_1100.kcm:$(TARGET_COPY_OUT_SYSTEM)/usr/keychars/Vendor_484b_Product_1100.kcm \
        $(LOCAL_PATH)/Vendor_484b_Product_1100.idc:$(TARGET_COPY_OUT_SYSTEM)/usr/idc/Vendor_484b_Product_1100.idc

# Key layouts for external controllers that Android 11 gets wrong or lacks (DualSense,
# Xbox pads xpad only knows by maker, newer Xbox Bluetooth IDs, Nintendo pads), see the
# comment at the top of each file
GAMEPADS_PATH := device/gameconsole/common/gamepads
PRODUCT_COPY_FILES += \
        $(foreach f,$(notdir $(wildcard $(GAMEPADS_PATH)/keylayout/*.kl)),\
            $(GAMEPADS_PATH)/keylayout/$(f):$(TARGET_COPY_OUT_SYSTEM)/usr/keylayout/$(f))

# Build and run only ART
PRODUCT_RUNTIMES := runtime_libart_default

# Power menu stats panel: CPU, temperature, battery and RAM with small graphs of the last
# 10 minutes above the power menu buttons (frameworks/base night/ux7-power-menu-stats).
# persist.sys.power_menu_stats=0 hides it and stops its sampling, =1 brings it back.
PRODUCT_PRODUCT_PROPERTIES += \
	ro.andr36oid.power_menu_stats=true

# The biggest size Android may draw in while Remote Control has the console's screen off:
# the H.264 encoder's limit
PRODUCT_PRODUCT_PROPERTIES += ro.andr36oid.remote_screen=1920x1080

# Shown in Settings > About console and in the boot animation
ANDR36OID_VERSION := $(shell device/gameconsole/common/version.sh $(TARGET_BUILD_VARIANT))
PRODUCT_PRODUCT_PROPERTIES += \
	ro.andr36oid.version=$(ANDR36OID_VERSION)

# Build channel (night|beta|release), from build-image.sh's exported kind. These
# images are userdebug even for release, so build.type/debuggable cannot tell a
# release apart - this prop can. It gates debug-only behaviour (e.g. the subsystem
# broker forcing adbd up during a session) OFF on release. Defaults to release so a
# plain `m` (no kind exported) is treated as a release and never leaks debug paths.
ANDR36OID_CHANNEL := $(if $(ANDR36OID_BUILD_KIND),$(ANDR36OID_BUILD_KIND),release)
PRODUCT_PRODUCT_PROPERTIES += \
	ro.andr36oid.channel=$(ANDR36OID_CHANNEL)

# Apps that ask for portrait stay upright in the middle of the landscape screen with black
# bars, instead of turning the picture sideways (frameworks/base night/o2-portrait).
# adb shell wm fixed-to-user-rotation disabled brings back the old behaviour.
PRODUCT_PRODUCT_PROPERTIES += \
	ro.andr36oid.fixed_rotation=true

# Holding FN shows the list of FN shortcuts (frameworks/base night/ux3-fn-help)
PRODUCT_PRODUCT_PROPERTIES += \
	ro.andr36oid.fn_help=true

# FN + button shortcuts (frameworks/base PhoneWindowManager). Tells the quick start guide
# to list them. persist.sys.fn_hotkeys=0 turns them off.
PRODUCT_PRODUCT_PROPERTIES += \
	ro.andr36oid.fn_hotkeys=true

# FN + B opens the power menu's App switcher page (frameworks/base night/o2-fn-switcher).
# Tells the quick start guide and Buttons and shortcuts to list it.
PRODUCT_PRODUCT_PROPERTIES += \
	ro.andr36oid.fn_switcher=true

# FN + L2 shows or hides the performance overlay (frameworks/base night/ux3-fn-overlay)
PRODUCT_PRODUCT_PROPERTIES += \
	ro.andr36oid.fn_overlay=true

# Apps for beta testers (beta-apps/README.md), on AUTOAPK, offered unticked on the
# setup's app page, in every build but release builds
ifeq ($(filter %-release,$(ANDR36OID_VERSION)),)
PRODUCT_PACKAGES += \
	andr36oid-beta-apps
endif

# The system WebView: Thorium's, instead of LineageOS's (webview/)
PRODUCT_PACKAGES += \
	ThoriumWebView

# Joystick as mouse
PRODUCT_PACKAGES += \
	joyMouse \
	JoyMouseSettings

# Touch controls: per-app layouts that turn buttons and sticks into touches for
# touchscreen-only games (Settings > Touch controls, FN + L1 in a game). The joyMouse daemon
# does the touching through a virtual touchscreen, described by the .idc
PRODUCT_PACKAGES += \
	TouchMapper \
	andr36oid-touchmap-share
PRODUCT_COPY_FILES += \
	$(LOCAL_PATH)/joyMouse/andr36oid_Touch_Controls.idc:$(TARGET_COPY_OUT_SYSTEM)/usr/idc/andr36oid_Touch_Controls.idc

# Performance overlay: FPS, CPU, temperature and battery on top of games
# (Settings > Performance overlay, Quick Settings tile once used)
PRODUCT_PACKAGES += \
	PerfOverlay

# Optional looks: R36S accent colours, wallpapers, retro UI sounds, boot animation
$(call inherit-product, device/gameconsole/common/themes/themes.mk)

# Save backup: daily and after-game backups of the save games to the internal storage,
# EASYROMS and USB drives, and restore (Settings top level, and in the app list)
PRODUCT_PACKAGES += \
	SaveBackup \
	andr36oid-savebackup

# Button mapping and profiles (Settings > Button mapping, Quick Settings tile)
PRODUCT_PACKAGES += \
	ButtonMapper

# Controllers: connected pads with battery and RetroArch player, who is player 1 in
# RetroArch, Bluetooth pairing with the buttons only (Settings > Controllers)
PRODUCT_PACKAGES += \
	andr36oidControllers \
	andr36oid-gpio-scan

# CPU overclock (Settings > CPU overclock, Quick Settings tile once used)
PRODUCT_PACKAGES += \
	CpuOverclock

# Settings > Battery > Deep sleep: the firmware's sleep steps, for finding sleep freezes
PRODUCT_PACKAGES += \
	DeepSleep

# Settings > System > Kernel Tweaks: low-level kernel switches for hardware trouble
PRODUCT_PACKAGES += \
	KernelTweaks \
	andr36oid-ktweaks \
	andr36oid-hz-preview

# GPU and memory clock caps while games run, so the heat budget goes to the CPU (smartcap/)
PRODUCT_PACKAGES += andr36oid-smartcap

PRODUCT_PACKAGES += SubsystemSetup # Settings > System: andr36oid Subsystem for Linux
PRODUCT_PACKAGES += org.andr36oid.syncsettings # Settings > System: library and RetroArch sync

# Play 3DS games built with the Pocket Native PC kit.
PRODUCT_PACKAGES += PocketNative
# Boot-time hold-START reader used by the subsystem broker/rc to pick the boot OS
PRODUCT_PACKAGES += andr36oid-keyheld
PRODUCT_PACKAGES += andr36oid-mustard-volume
# Namespace supervisor: opts the guest PID namespace into the native dArkOSen input
# ABI (PR_ANDR36OID_GUEST) before the display handoff. The broker aborts a session
# without it (/system/bin/andr36oid-guest), so it must ship alongside the wrapper .sh.
PRODUCT_PACKAGES += andr36oid-guest
PRODUCT_PACKAGES += andr36oid-fn-watch
# MAME chdman for Yasaburo's "Compress to CHD" (disc games to CHD on the console)
PRODUCT_PACKAGES += chdman
# RGB lights (Settings > Display > RGB lights), shown only on consoles with an
# RGB LED (R36 Ultra); off unless chosen
PRODUCT_PACKAGES += \
	RgbLights

# Boot-time default seed for the R36 Ultra stick-ring keros LED. Lights a fresh
# unit out of the box but never overrides a saved choice (incl. "off"); no-op on
# consoles without the keros node. Run from init.rk30board.rc "on boot".
PRODUCT_PACKAGES += \
	andr36oid-keros-seed \
	andr36oid-stickled-preset

# Status light (Settings > Display > Status light): battery, charging and notification
# colours of the LED by the power button, on consoles whose DTB has the status LED
PRODUCT_PACKAGES += \
	StatusLight

# Black frame insertion (Settings > Display, only at 100 Hz or more): after PakoVM's BFI
PRODUCT_PACKAGES += \
	BlackFrameInsertion

# USB mode: switches the OTG port between host and device (adb, MTP)
# (Settings > USB mode, Quick Settings tile once used)
PRODUCT_PACKAGES += \
	UsbMode

# Standalone Flipper emulator, when its R36S prebuilt has been supplied
$(call inherit-product, device/gameconsole/common/FlipperApp/product.mk)

# Credits, an easter egg behind the andr36oid version in Settings > About console
PRODUCT_PACKAGES += \
	andr36oidCredits

# Quick start guide (Settings > Quick start guide), and its tutorial once after the first
# setup. The first-start launcher is only shipped as an APK: gameconsole-emu installs it as a
# user app while the setup wizard runs, and the guide uninstalls it after the tutorial.
PRODUCT_PACKAGES += \
	andr36oidGuide \
	andr36oidFirstStart-preinstall

# Controller test (Settings > Controller test)
PRODUCT_PACKAGES += \
	ControllerTest

# Smoothness test (Settings > Display > Panel overclocking)
PRODUCT_PACKAGES += \
	SmoothnessTest

# Low battery warning on top of games (Settings > Battery > Low battery warning),
# game mode: Do Not Disturb while playing (Settings > Game mode, Quick Settings tile),
# and Continue playing: back into the last game (tile, FN + A, power menu); its root
# helper reads RetroArch's and PPSSPP's last game
PRODUCT_PACKAGES += \
	GameComfort \
	andr36oid-gamecomfort

# BIOS check: which BIOS files are missing or wrong, copies the good ones to RetroArch
# (Settings top level, and in the app list)
PRODUCT_PACKAGES += \
	BiosCheck \
	andr36oid-bioscheck

# Sound settings launches this package for notification and alarm sound selection.
PRODUCT_PACKAGES += \
	SoundPicker

# Remove phone packages that added by default product configuration
PRODUCT_PACKAGES += \
    	remove-BlockedNumberProvider \
    	remove-Telecom \
    	remove-TeleService \
    	remove-MmsService \
	remove-Traceur \
	remove-HTMLViewer \
	remove-UserDictionaryProvider \
	remove-SimAppDialog \
	remove-SecureElement \
	remove-EasterEgg \
	remove-CalendarProvider \
	remove-BookmarkProvider \
	remove-BasicDreams \
	remove-LatinIME \
	remove-DeskClock \
	remove-Contacts \
	remove-Calendar \
    	remove-ExactCalculator \
    	remove-Etar \
    	remove-Email \
		remove-TrebuchetQuickStepGo \
		remove-TrebuchetQuickStep \
	remove-Camera2 \
	remove-Exchange2 \
	remove-LiveWallpapersPicker \
	remove-PhotoTable \
	remove-QuickAccessWallet \
	remove-QuickSearchBox \
	remove-Seedvault \
	remove-WAPPushManager \
	remove-cameraserver \
	remove-android.hardware.cas@1.2-service

# Play time: time played per day, most played apps, break reminders (Settings > Play time)
PRODUCT_PACKAGES += \
	andr36oidPlayTime

# Remote Control: the console in a computer's browser on the same Wi-Fi (screen, buttons,
# files, clipboard). Hidden among the apps until a Wi-Fi adapter was seen once; nothing of
# it runs until it is turned on.
PRODUCT_PACKAGES += \
	andr36oidRemoteControl

# Cast: a phone's screen on the console, hidden among the apps by default
PRODUCT_PACKAGES += \
	andr36oidCast

# Parts of Android's apps that only cost memory and start time on a console
PRODUCT_COPY_FILES += \
	$(LOCAL_PATH)/configs/permissions/andr36oid-components.xml:$(TARGET_COPY_OUT_SYSTEM)/etc/sysconfig/andr36oid-components.xml

# Run the network stack and tethering inside system_server instead of
# two separate persistent processes (same as Android Go).
PRODUCT_PACKAGES += \
	InProcessNetworkStack \
	com.android.tethering.inprocess

# App prune 1: apps that start at every boot but can't do anything on this console (work profile setup, DSU loader, old launcher fixer)
PRODUCT_PACKAGES += \
	remove-ManagedProvisioning \
	remove-DynamicSystemInstallationService \
	remove-OneTimeInitializer

# App prune 2: print apps (printing is already turned off)
PRODUCT_PACKAGES += \
	remove-PrintSpooler \
	remove-BuiltInPrintService \
	remove-PrintRecommendationService

# App prune 3: backup helpers (backup is already turned off)
PRODUCT_PACKAGES += \
	remove-LocalTransport \
	remove-SharedStorageBackup \
	remove-BackupRestoreConfirmation

# Hide features we do not want services started for (backup).
PRODUCT_COPY_FILES += \
	$(LOCAL_PATH)/configs/permissions/gameconsole_unavailable_features.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/gameconsole_unavailable_features.xml
 	
PRODUCT_PACKAGES += \
	usb_modeswitch \
	Yasaburo \
	LeanbackIME \

# Offline game-picture names. Pictures themselves are fetched only by the visible launcher.
PRODUCT_COPY_FILES += \
	$(LOCAL_PATH)/configs/yasaburo/game-pictures.zip:$(TARGET_COPY_OUT_SYSTEM)/etc/gameconsole/yasaburo/game-pictures.zip

# On-screen keyboard made for the controller (key grid or stick typing), a second
# keyboard to choose in Settings. The Android TV keyboard above stays the default.
PRODUCT_PACKAGES += \
	GamepadKeyboard

# Preinstalled emulators (RetroArch + libretro cores, PPSSPP), see emulators/README.md.
# Our free images include the SNES and Genesis cores that forbid commercial use.
GAMECONSOLE_EMU_NONCOMMERCIAL_CORES := true
$(call inherit-product, device/gameconsole/common/emulators/emulators.mk)

# Extra FOSS apps (game streaming, video player, stand-alone emulators),
# installed on first boot like the emulators, see foss-apps/README.md.
$(call inherit-product, device/gameconsole/common/foss-apps/foss-apps.mk)

# A few free lo-fi tracks for the music player, on AUTOAPK until the first start
# copies them into Music, see examplemusic/Android.mk.
PRODUCT_PACKAGES += \
	example-music

# Root is Magisk, baked into the ramdisk by the device mkimg.sh (see magisk/README.md).
# The app is preinstalled so it works offline from the first boot.
PRODUCT_PACKAGES += \
    MagiskApp

# Exclude AudioFX
TARGET_EXCLUDES_AUDIOFX := true

# Netutils
PRODUCT_PACKAGES += \
	android.system.net.netd@1.0 \
	libandroid_net \
	netutils-wrapper-1.0

# Settings > Network & internet > Ethernet (USB adapters, USB tethering from a phone)
PRODUCT_PACKAGES += \
	EthernetSettings

# WiFi Display
PRODUCT_PACKAGES += \
	libaacwrapper \
	libnl \

PRODUCT_DEFAULT_PROPERTY_OVERRIDES += \
	ro.surface_flinger.max_frame_buffer_acquired_buffers=3 \
	ro.surface_flinger.start_graphics_allocator_service=1 \
	ro.surface_flinger.supports_background_blur=1 \

PRODUCT_PROPERTY_OVERRIDES += \
	ro.logd.auditd=false \

#PRODUCT_PROPERTY_OVERRIDES += \
#	ro.logd.size=1M \
#	logd.logpersistd=logcatd \
#	logd.logpersistd.size=30 \

#    
#      debug.stagefright.ccodec=0

#PRODUCT_PROPERTY_OVERRIDES += \
#	ro.lmk.use_psi=true	\

# lmkd (PSI mode): react to 200ms partial stalls instead of 70ms so short hiccups
# don't kill. On 1 GB consoles it also kills a cached app once 30% of the page cache
# is refaulting (default 100%), since page cache reloads from the SD card stall the
# game in front: ro.lmk.thrashing_limit(_decay) depend on the RAM size and are set on
# early-init in init.rk30board.rc (andr36oid-memprofile.sh).
PRODUCT_PROPERTY_OVERRIDES += \
	ro.lmk.psi_partial_stall_ms=200


PRODUCT_PROPERTY_OVERRIDES += \
	debug.hwui.renderer=skiagl \
	debug.hwui.use_buffer_age=false \
	debug.hwui.use_partial_updates=false \
	debug.sf.disable_backpressure=1 \
	vendor.hwc.compose_policy=6 \
	vendor.hwc.device.primary=DSI \
	ro.config.media_vol_steps=45 \
	audio.safemedia.bypass=true \
	vendor.gralloc.no_afbc_for_fb_target_layer = 1 \

# Stick calibration (Settings > Calibrate sticks); the joypad driver applies it, init hands
# it over at boot (init.rk30board.rc)
PRODUCT_PACKAGES += \
	StickCalibration

# librkskia
PRODUCT_PACKAGES += \
	librkskia \

	
# Problem report: saves logs to EASYROMS for bug reports (Settings > System)
PRODUCT_PACKAGES += \
	ProblemReport \
	andr36oid-report
PRODUCT_SYSTEM_DEFAULT_PROPERTIES += ro.andr36oid.crash_log_lines=32

# omx
PRODUCT_PACKAGES += \
    	libomxvpu_enc \
    	libomxvpu_dec \
    	libRkOMX_Resourcemanager \
    	libRkOMX_Basecomponent \
    	libRkOMX_OSAL \
    	libOMX_Core \

# SD card check: speed test and fake card check (Settings > Storage)
PRODUCT_PACKAGES += \
	CardCheck \
	andr36oid-cardcheck

# Built-in eMMC (Settings > System): the chip's details and backups of it, on consoles whose
# eMMC Kernel Tweaks can switch on
PRODUCT_PACKAGES += \
	EmmcTool \
	andr36oid-emmc

# eMMC Installation (Settings > System): andr36oid from the SD card onto the built-in eMMC,
# with a backup of the stock one, each step proven before the next (emmcinstall/)
PRODUCT_PACKAGES += \
	andr36oid-emmcinstall \
	andr36oid-datacard

# Free up space (Settings > Storage): old save states, backups, caches, screenshots,
# APKs and duplicate ROMs; low space and EASYROMS error notifications
PRODUCT_PACKAGES += \
	StorageCare \
	NetworkFolder \
	andr36oid-storagecare

# APK installer: at start, offers to install the APKs in EASYROMS/apk
PRODUCT_PACKAGES += \
	ApkInstall \
	andr36oid-apkinstall

# Camera omx-plugin vpu akmd libion_rockchip_ext
#    	
PRODUCT_PACKAGES += \
    	libvpu \
    	libstagefrighthw \
    	libstagefright_wfd \
    	libgralloc_priv_omx \
    	libion \
    	akmd \
    	libion_ext \

# libvpu
PRODUCT_PACKAGES += \
    libffmpeg_58 \
    libiconv \
    libjpeghwenc \
    libmpp \
    librk_vpuapi \
    librtopus \

PRODUCT_PROPERTY_OVERRIDES += \
	config.disable_rtt=true \
	config.disable_bluetooth=false \
	config.disable_vrmanager=true \
	config.disable_consumerir=true \
	config.disable_cameraservice=true \

# adb over the network listens on 5555, the usual adb port. Not 5037: adbd running as root
# ("adb root") keeps 5037 for its own server socket, so it could no longer listen for adb there.
PRODUCT_PROPERTY_OVERRIDES += \
	ro.radio.noril=yes \
	ro.lockscreen.disable.default=true \
	persist.adb.tcp.port=5555 \
	persist.sys.zram_enabled=1 \
	persist.sys.disable_rescue=true \
	persist.sys.purgeable_assets=1 \
	ro.kernel.android.checkjni=0 \
	debug.sf.nobootanimation=0
	
# Disable stats logging & monitoring
PRODUCT_PROPERTY_OVERRIDES += \
	debug.atrace.tags.enableflags=0 \
	debugtool.anrhistory=0 \
	ro.com.google.locationfeatures=0 \
	ro.com.google.networklocation=0 \
	profiler.debugmonitor=false \
	profiler.launch=false \
	profiler.hung.dumpdobugreport=false \
	persist.service.pcsync.enable=0 \
	persist.service.lgospd.enable=0 \

# Disable Scudo outside of eng builds to save RAM.
PRODUCT_DISABLE_SCUDO := true
PRODUCT_MINIMIZE_JAVA_DEBUG_INFO := true

# Android Go low-RAM mode (ro.config.low_ram) on 1 GB consoles only: set on early-init in
# init.rk30board.rc by RAM size (andr36oid-memprofile.sh), so it is not in build.prop.
# Trade-offs: no multi-window/PiP or bubbles, system_server windows
# draw in software, apps that check isLowRamDevice() use less memory.

# No memory group per app process (low_ram turns them on by default): 90-odd groups
# of about 17 KB each. Apps then go to /acct/uid_*/pid_* (cpuacct) for killing and
# accounting, system_server stays in the root group, and lmkd (PSI mode, unaffected)
# no longer sets per-app soft limits. The memory controller itself stays mounted for
# the container groups (/dev/memcg/andr36oid-*); the freezer is cgroup v2 and separate.
PRODUCT_PROPERTY_OVERRIDES += \
     ro.config.per_app_memcg=false

# Trial 2026-12-03 (L36): system_server and the boot image fully compiled (speed) for a
# quicker start. Kept only if idle RAM grows by less than 15 MB (owner); otherwise back to
# speed-profile for system_server and the generic boot-image profile.
PRODUCT_SYSTEM_SERVER_COMPILER_FILTER := speed
PRODUCT_USE_PROFILE_FOR_BOOT_IMAGE := false

# Apps with a real profile below use speed-profile; keep the storage-saving
# quicken fallback for other shipped apps. An empty speed-profile is not a warm
# native-code cache. Fully compile only these small first-run UI modules.
PRODUCT_DEX_PREOPT_DEFAULT_COMPILER_FILTER := quicken
PRODUCT_DEXPREOPT_SPEED_APPS += LineageSetupWizard andr36oidGuide Yasaburo

# Profiles for compiling apps ahead of time: a <module>.prof here makes the build
# compile that app with speed-profile (only the methods in the profile, plus an app
# image) instead of quicken. See dexpreopt-profiles/README.md.
PRODUCT_DEX_PREOPT_PROFILE_DIR := device/gameconsole/common/dexpreopt-profiles

# Always preopt extracted APKs to prevent extracting out of the APK for gms
# modules.
PRODUCT_ALWAYS_PREOPT_EXTRACTED_APK := true

# Do not generate libartd.
PRODUCT_ART_TARGET_INCLUDE_DEBUG_BUILD := false

# Enable updating of APEXes
$(call inherit-product, $(SRC_TARGET_DIR)/product/updatable_apex.mk)

# Flatten APEXs for performance
OVERRIDE_TARGET_FLATTEN_APEX := true

# No IORap prefetching and no perfetto daemons. iorapd is meant for large
# memory devices and keeps itself plus traced/traced_probes resident.
PRODUCT_PRODUCT_PROPERTIES += \
    ro.iorapd.enable=false \
    persist.traced.enable=0

# set threshold to filter unused apps
PRODUCT_PROPERTY_OVERRIDES += \
pm.dexopt.downgrade_after_inactive_days=10

# Keep runtime boot passes cheap for APKs that cannot use shipped odex (notably
# updatable APEX APKs). Native code for the home screens and first-run UI is built
# above, rather than compiled on the handheld while system_server is starting.
# Install/idle/OTA can use real profiles later; preserve the shared-code fallback.
PRODUCT_PROPERTY_OVERRIDES += \
	pm.dexopt.first-boot=verify \
	pm.dexopt.boot=verify \
	pm.dexopt.install=speed-profile \
	pm.dexopt.bg-dexopt=speed-profile \
	pm.dexopt.ab-ota=speed-profile \
	pm.dexopt.inactive=verify \
	pm.dexopt.shared=speed

# Dedupe VNDK libraries with identical core variants.
TARGET_VNDK_USE_CORE_VARIANT := true

# DTB hint: at every start, BOOT/dtb-hint.txt says whether the DTB fits the console
# and which folder to try if not (DtbHint/)
PRODUCT_PACKAGES += \
	andr36oid-dtbhint

# Who stopped adb (and so Wi-Fi debugging), logged to /data/misc/andr36oid-adbwatch.log (AdbWatch/)
PRODUCT_PACKAGES += \
	andr36oid-adbwatch \
	andr36oid-restartlog \
	andr36oid-cardremount

# Let the kernel read ahead across Dex page faults on compressed EROFS.
PRODUCT_PROPERTY_OVERRIDES += \
	dalvik.vm.madvise-random=false

# Give slow-starting apps more time before the ANR dialog pops up
# (needs patches/frameworks/base/0001-am-wm-Make-ANR-timeouts-scalable...).
# 3 = 15s input, 30s foreground broadcast, 60s service timeouts.
PRODUCT_PROPERTY_OVERRIDES += \
	ro.config.anr_timeout_multiplier=3

PRODUCT_TYPE := go
$(call inherit-product-if-exists, vendor/gapps/gapps.mk)

# Battery details: voltage, current, charge times and a 24 hour graph (Settings > Battery)
PRODUCT_PACKAGES += \
	BatteryDetails

# Display comfort: Extra dim and Screen colors on Settings > Display (Settings and
# frameworks/base night/o2-display). Extra dim and Night Light use the display color
# table (kernel color_lut), Screen colors the display saturation stage (Rockchip composer
# persist.vendor.saturation.main)
PRODUCT_PRODUCT_PROPERTIES += \
	ro.andr36oid.extra_dim=true \
	ro.andr36oid.screen_colors=true

# Every build but a release keeps logcat on the card in /data/misc/logd (16 files of
# 2 MB, the oldest dropped), so a problem can be read from the card afterwards; adb is
# often not available on a test console. ANDR36OID_BUILD_KIND comes from build-image.sh
# (night, beta, release); a build without it counts as a release, so logcat stays off.
ifneq ($(filter-out release,$(ANDR36OID_BUILD_KIND)),)
PRODUCT_PRODUCT_PROPERTIES += \
    logd.logpersistd=logcatd \
    logd.logpersistd.size=16
# logcatd and its init script: Android only adds them through the debug package list,
# which this build doesn't use, so without this the setting above starts nothing
PRODUCT_PACKAGES += \
    logpersist.start
# The kernel log goes into logcat's kernel buffer too, so it is saved with it: a hang,
# a watchdog restart or a power-off keeps the kernel side on the card as well, not
# only in RAM (pstore keeps it only through a reset)
PRODUCT_PROPERTY_OVERRIDES += \
    ro.logd.kernel=true
else
PRODUCT_PROPERTY_OVERRIDES += \
    ro.logd.kernel=false
# No symbol tables for JIT-compiled code on release builds (RAM and JIT thread time in every app)
PRODUCT_PROPERTY_OVERRIDES += \
    dalvik.vm.minidebuginfo=false
endif

PRODUCT_PACKAGES += andr36oid-pad-codes

# GRC802 uses separate GPIO-button and direct-SARADC input devices.
PRODUCT_COPY_FILES += \
    device/gameconsole/common/grc802/GRC802_Gamepad.kl:$(TARGET_COPY_OUT_SYSTEM)/usr/keylayout/GRC802_Gamepad.kl \
    device/gameconsole/common/grc802/grc802-joystick.kl:$(TARGET_COPY_OUT_SYSTEM)/usr/keylayout/grc802-joystick.kl

# OkRoll names its separate direct-SARADC input after the DT node, play_joystick.
# RX/RY are the right stick; Android gamepads conventionally expose it as Z/RZ.
PRODUCT_COPY_FILES += \
    device/gameconsole/common/gamepad/play_joystick.kl:$(TARGET_COPY_OUT_SYSTEM)/usr/keylayout/play_joystick.kl

# Attended RK915 wake trial, for test images only: ANDR36OID_RK915_TRIAL=<key>
# (k30-g2, k30-g7, k31-g2, k31-g7) packs that one candidate module, DISARMED
# unless the owner creates the armed marker. Unset: nothing is packed, and the
# hotfix helper's one stat finds no loader to run.
ifneq ($(ANDR36OID_RK915_TRIAL),)
PRODUCT_PACKAGES += andr36oid-rk915-trial-watchdog
PRODUCT_COPY_FILES += \
    device/gameconsole/common/rk915-trial/loader.sh:system/etc/andr36oid-rk915-trial-loader.sh \
    device/gameconsole/common/rk915-trial/control.sh:system/etc/andr36oid-rk915-trial-control.sh \
    device/gameconsole/common/rk915-trial/vendor/$(ANDR36OID_RK915_TRIAL)/rk915.ko:$(TARGET_COPY_OUT_VENDOR)/etc/andr36oid-rk915-trial/$(ANDR36OID_RK915_TRIAL)/rk915.ko \
    device/gameconsole/common/rk915-trial/vendor/$(ANDR36OID_RK915_TRIAL)/manifest.conf:$(TARGET_COPY_OUT_VENDOR)/etc/andr36oid-rk915-trial/$(ANDR36OID_RK915_TRIAL)/manifest.conf
endif

# Owner-qualified idle defaults. Kernel boot arguments with 0 keep the eager path.
PRODUCT_SYSTEM_DEFAULT_PROPERTIES += ro.andr36oid.lazy_zygote32=1

# The native watcher samples battery history; Java remains the fallback if unavailable.
PRODUCT_PRODUCT_PROPERTIES += persist.andr36oid.ram.boot_batterydetails=1

# Start receivers with nothing to do on this console stay off (GameComfort BootEligibility,
# checked at every start): USB mode's console link while no USB device is plugged in, eMMC
# Installation on consoles without a built-in eMMC that is switched on. When one is needed
# again, GameComfort switches it back on and runs it in the same start. 0 turns a gate off.
PRODUCT_PRODUCT_PROPERTIES += persist.andr36oid.ram.boot3_usbmode=1 persist.andr36oid.ram.boot3_emmc=1

# One cached-helper pass at five minutes, separately switchable from the early trim.
PRODUCT_PRODUCT_PROPERTIES += persist.andr36oid.boot_trim_helpers=1

PRODUCT_SYSTEM_DEFAULT_PROPERTIES += ro.andr36oid.lazy_ime=1 ro.andr36oid.no_inline_autofill=0

PRODUCT_SYSTEM_DEFAULT_PROPERTIES += ro.andr36oid.lazy_bluetooth=1

# Background containers: private roots/limits and native init manager.
PRODUCT_PACKAGES += \
    andr36oid-nsrun \
    andr36oid-container.sh \
    andr36oid-container-net.sh \
    andr36oid-container-init.sh
# Idle RAM carve-out items: each one is a folder under ram-carveout/ with a
# product.mk (packages, properties) and, if it removes modules, an Android.mk.
# Delete a folder to undo that item.
-include $(sort $(wildcard device/gameconsole/common/ram-carveout/*/product.mk))

PRODUCT_COPY_FILES += \
    $(LOCAL_PATH)/PortMaster/background/andr36oid-background.rc:$(TARGET_COPY_OUT_VENDOR)/etc/init/andr36oid-background.rc \
    $(LOCAL_PATH)/PortMaster/broker/andr36oid-container-catalog.sh:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-container-catalog.sh

# Mainline U-Boot proper, using C11's vendor first-stage loader. The trust (no OP-TEE since
# 2026-12-20) ships here too: an update writes it over the older trust with OP-TEE.
ANDR36OID_OTA_CLASSIC_SWITCH ?= true
ifneq ($(ANDR36OID_OTA_CLASSIC_SWITCH),true)
ifneq ($(ANDR36OID_OTA_CLASSIC_SWITCH),false)
$(error ANDR36OID_OTA_CLASSIC_SWITCH must be true or false)
endif
endif
PRODUCT_SYSTEM_DEFAULT_PROPERTIES += ro.andr36oid.ota.classic_switch=$(ANDR36OID_OTA_CLASSIC_SWITCH)
PRODUCT_COPY_FILES += \
    $(LOCAL_PATH)/bootloader/classic/uboot.img:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-bootloader/classic/uboot.img \
    $(LOCAL_PATH)/bootloader/classic/manifest.json:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-bootloader/classic/manifest.json \
    device/gameconsole/r36s/bootloader/trust.img:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid-bootloader/classic/trust.img

# Avoid boot-time shader priming competing with the first visible frames.
PRODUCT_SYSTEM_DEFAULT_PROPERTIES += service.sf.prime_shader_cache=0
