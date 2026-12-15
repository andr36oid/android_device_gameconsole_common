# Rooted debugging is off by design; adbd only asks this service on 'adb root'.
PRODUCT_PACKAGES += \
    remove-adb_root
