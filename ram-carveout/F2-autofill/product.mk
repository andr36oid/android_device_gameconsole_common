# No autofill service is configured; the manager still binds the inline
# suggestion renderer in android.ext.services.
PRODUCT_COPY_FILES += \
    device/gameconsole/common/ram-carveout/F2-autofill/unavailable.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/andr36oid_carveout_autofill.xml
