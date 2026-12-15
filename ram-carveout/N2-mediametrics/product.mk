# Media metrics only feed dumpsys media.metrics and statsd (not running).
PRODUCT_PACKAGES += \
    remove-mediametrics
# Clients read this once per process and then never look the service up,
# so leaving the daemon out costs no 5 s service-lookup waits.
PRODUCT_PROPERTY_OVERRIDES += media.metrics.enabled=0
