# Optional looks, all off by default (see themes/Android.mk).

# Accent colours matched to the R36S shells (picked like the LineageOS accents)
PRODUCT_PACKAGES += \
	andr36oidBlackAccent \
	andr36oidWhiteAccent \
	andr36oidPurpleAccent \
	andr36oidBlueAccent \
	andr36oidYellowAccent \
	andr36oidRedAccent \
	andr36oidGreenAccent \
	andr36oidOrangeAccent

# Wallpapers drawn for 640x480 and 720x720 (replaces LineageOS' Backgrounds)
PRODUCT_PACKAGES += \
	andr36oidWallpapers

# Retro UI sounds (d-pad moves, A, keyboard, charger), on by default. With
# persist.andr36oid.ui_sounds=retro the audio service reads audio_assets_retro.xml
# (frameworks/base SoundEffectsHelper) instead of the framework's sound list; the
# charger sound's default is in the SettingsProvider overlay. Settings > Personalization
# switches to Android's (=android, kept over this default).
PRODUCT_PRODUCT_PROPERTIES += \
	persist.andr36oid.ui_sounds=retro

PRODUCT_COPY_FILES += \
	device/gameconsole/common/themes/sounds/audio_assets_retro.xml:$(TARGET_COPY_OUT_PRODUCT)/etc/andr36oid/audio_assets_retro.xml \
	$(foreach f,move select key key_space key_delete key_return key_invalid charging,\
		device/gameconsole/common/themes/sounds/audio/$(f).ogg:$(TARGET_COPY_OUT_PRODUCT)/media/audio/ui/andr36oid/$(f).ogg)

# PCM copies of the UI clicks (both sets): the audio service plays these from static tracks, so no
# media service has to start to decode them (frameworks/base SoundEffectsHelper, 2026-12-20)
PRODUCT_COPY_FILES += \
	$(foreach f,move select key key_space key_delete key_return key_invalid,\
		device/gameconsole/common/themes/sounds/audio/$(f).wav:$(TARGET_COPY_OUT_PRODUCT)/media/audio/ui/andr36oid/$(f).wav) \
	$(foreach f,Effect_Tick KeypressStandard KeypressSpacebar KeypressDelete KeypressReturn KeypressInvalid,\
		device/gameconsole/common/themes/sounds/android-wav/$(f).wav:$(TARGET_COPY_OUT_PRODUCT)/media/audio/ui/$(f).wav)

# Optional boot animations, chosen in Settings > Personalization.
PRODUCT_COPY_FILES += \
	$(foreach boot_style,retro orbit signal cartridge xp,device/gameconsole/common/themes/bootanimation/bootanimation-$(boot_style).zip:$(TARGET_COPY_OUT_SYSTEM)/media/bootanimation-$(boot_style).zip) \
	device/gameconsole/common/themes/bootanimation/NOTICE-xp.txt:$(TARGET_COPY_OUT_SYSTEM)/etc/andr36oid/bootanimation-xp-NOTICE.txt \
	device/gameconsole/common/themes/bootanimation/andr36oid-bootanim.rc:$(TARGET_COPY_OUT_SYSTEM)/etc/init/andr36oid-bootanim.rc

# Settings > Personalization: accent colour, UI sounds, boot animation
PRODUCT_PACKAGES += \
	ConsoleLook
