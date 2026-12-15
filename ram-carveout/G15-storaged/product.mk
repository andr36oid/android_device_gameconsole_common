# Apply with the StorageManagerService change in the same patch.
PRODUCT_PACKAGES += \
    remove-storaged
PRODUCT_PRODUCT_PROPERTIES += ro.andr36oid.storaged=false
