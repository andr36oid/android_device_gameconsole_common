# No phone, no Telecom app (remove-Telecom), no SIP stack. Apps that
# ask must see that calls are not possible.
PRODUCT_COPY_FILES += \
    device/gameconsole/common/ram-carveout/G04-telecom/unavailable.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/andr36oid_garbage_telecom.xml
