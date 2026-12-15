# drm.service.enabled is unset, so every DrmManagerClient is the no-op client
# and never talks to drmserver (DrmManagerClientImpl.cpp:56).
PRODUCT_PACKAGES += \
    remove-drmserver
