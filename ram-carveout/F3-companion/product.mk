# Companion pairing (watches, phone companion apps) has no use here.
PRODUCT_PACKAGES += \
    remove-CompanionDeviceManager
PRODUCT_COPY_FILES += \
    device/gameconsole/common/ram-carveout/F3-companion/unavailable.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/andr36oid_carveout_companion.xml
