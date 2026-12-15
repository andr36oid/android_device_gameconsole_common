# Device controls (smart home tiles in the power menu): no such
# apps, no touchscreen. SystemUI then skips the controls component.
PRODUCT_COPY_FILES += \
    device/gameconsole/common/ram-carveout/G03-controls/unavailable.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/andr36oid_garbage_controls.xml
