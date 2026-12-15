# Contacts and call log database (android.process.acore). Contacts, Dialer,
# Calendar and Email are already left out; nothing on the image writes contacts.
LOCAL_PATH := $(call my-dir)

include $(CLEAR_VARS)
LOCAL_MODULE := remove-ContactsProvider
EXECUTABLES.remove-ContactsProvider.OVERRIDES := ContactsProvider
include $(BUILD_PHONY_PACKAGE)
