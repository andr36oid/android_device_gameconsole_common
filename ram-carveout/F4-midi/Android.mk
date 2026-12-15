# Trade-off: USB and Bluetooth MIDI keyboards stop working in music apps.
LOCAL_PATH := $(call my-dir)

include $(CLEAR_VARS)
LOCAL_MODULE := remove-BluetoothMidiService
EXECUTABLES.remove-BluetoothMidiService.OVERRIDES := BluetoothMidiService
include $(BUILD_PHONY_PACKAGE)
