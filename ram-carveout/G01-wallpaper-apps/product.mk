# Needs the wallpaper service off (config_enableWallpaperService=false in
# overlay/frameworks/base/core/res/res/values/config.xml, in the working tree).
PRODUCT_PACKAGES += \
    remove-ThemePicker \
    remove-WallpaperCropper \
    remove-WallpaperBackup \
    remove-andr36oidWallpapers
