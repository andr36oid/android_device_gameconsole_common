# Trade-off: USB and Bluetooth MIDI keyboards stop working in music apps.
PRODUCT_PACKAGES += \
    remove-BluetoothMidiService
PRODUCT_COPY_FILES += \
    device/gameconsole/common/ram-carveout/F4-midi/unavailable.xml:$(TARGET_COPY_OUT_VENDOR)/etc/permissions/andr36oid_carveout_midi.xml
