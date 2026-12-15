# With config_enableWallpaperService=false nothing can show or set a wallpaper:
# the picker, the cropper, the backup agent and our wallpaper pack only take
# space. Settings hides its Wallpaper entry once ThemePicker is gone
# (WallpaperPreferenceController: component does not resolve). Accent colours
# stay: ConsoleLook writes the same setting and SystemUI applies it.
LOCAL_PATH := $(call my-dir)

include $(CLEAR_VARS)
LOCAL_MODULE := remove-ThemePicker
EXECUTABLES.remove-ThemePicker.OVERRIDES := ThemePicker
include $(BUILD_PHONY_PACKAGE)

include $(CLEAR_VARS)
LOCAL_MODULE := remove-WallpaperCropper
EXECUTABLES.remove-WallpaperCropper.OVERRIDES := WallpaperCropper
include $(BUILD_PHONY_PACKAGE)

include $(CLEAR_VARS)
LOCAL_MODULE := remove-WallpaperBackup
EXECUTABLES.remove-WallpaperBackup.OVERRIDES := WallpaperBackup
include $(BUILD_PHONY_PACKAGE)

include $(CLEAR_VARS)
LOCAL_MODULE := remove-andr36oidWallpapers
EXECUTABLES.remove-andr36oidWallpapers.OVERRIDES := andr36oidWallpapers
include $(BUILD_PHONY_PACKAGE)
