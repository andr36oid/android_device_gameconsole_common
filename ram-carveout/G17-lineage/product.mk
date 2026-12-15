# No Lineage system profiles and no Lineage trust warnings.
PRODUCT_PACKAGES += \
    remove-Profiles
PRODUCT_COPY_FILES += \
    device/gameconsole/common/ram-carveout/G17-lineage/unavailable.xml:$(TARGET_COPY_OUT_SYSTEM)/etc/permissions/andr36oid_garbage_lineage.xml
