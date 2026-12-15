#!/system/bin/sh
if [ "$#" -eq 1 ] && [ "$1" = after-mount ]; then
    . /system/etc/andr36oid-direct-early.sh
    early_graphics_start
    exit 0
fi

# /metadata is mounted before late-fs. Preserve the existing animated resize /
# first-setup display when this install has not completed its initial app setup.
# This helper does not inspect or change partition layouts.
if [ -f /metadata/andr36oid/direct-ready ] &&
    /system/bin/andr36oid-direct certified >/dev/null 2>&1; then
    exit 0
fi
setprop ctl.start vendor.hwcomposer-2-1
setprop ctl.start hwcomposer-2-1
setprop ctl.start surfaceflinger
setprop ctl.start bootanim
