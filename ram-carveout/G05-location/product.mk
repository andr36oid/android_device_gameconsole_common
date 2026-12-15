# No GNSS chip, no network location provider, no cell radio.
PRODUCT_COPY_FILES += \
    device/gameconsole/common/ram-carveout/G05-location/unavailable.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/andr36oid_garbage_location.xml
