# StatementService checks app links against websites at every app install
# (needs internet, results only matter for opening web links in apps).
# PacProcessor and ProxyHandler serve proxy auto-config (PAC) scripts, a
# corporate network feature.
LOCAL_PATH := $(call my-dir)

include $(CLEAR_VARS)
LOCAL_MODULE := remove-StatementService
EXECUTABLES.remove-StatementService.OVERRIDES := StatementService
include $(BUILD_PHONY_PACKAGE)

include $(CLEAR_VARS)
LOCAL_MODULE := remove-PacProcessor
EXECUTABLES.remove-PacProcessor.OVERRIDES := PacProcessor
include $(BUILD_PHONY_PACKAGE)

include $(CLEAR_VARS)
LOCAL_MODULE := remove-ProxyHandler
EXECUTABLES.remove-ProxyHandler.OVERRIDES := ProxyHandler
include $(BUILD_PHONY_PACKAGE)
