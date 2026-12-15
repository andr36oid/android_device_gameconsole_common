#!/system/bin/sh
# Keros Ultra keeps its existing fresh-unit rainbow. Untested GPIO rings start
# off; any explicit saved choice, including 0, always wins.
keros=/sys/class/leds/keros::ambient/brightness
initial=9
if [ ! -e "$keros" ]; then
    supported=0
    for dir in /sys/devices/platform/odroidgo3-joypad /sys/devices/platform/odroidgo3_joypad; do
        [ -r "$dir/led_mode" ] || continue
        read -r mode < "$dir/led_mode"
        [ -n "$mode" ] && [ "$mode" != unsupported ] && supported=1
    done
    [ "$supported" = 1 ] || exit 0
    initial=0
fi
cur=${1:-unset}
[ "$cur" != unset ] || cur=$(getprop persist.andr36oid.stickled.preset)
if [ -z "$cur" ]; then
    cur=$initial
    setprop persist.andr36oid.stickled.preset "$cur"
fi
sleep=${2:-unset}
[ "$sleep" != unset ] || sleep=$(getprop persist.andr36oid.stickled.sleep)
[ -z "$sleep" ] && setprop persist.andr36oid.stickled.sleep deepsleep
# Apply even if the preset predated this kernel; a retained choice need not
# produce another property change event when a driver appears after boot.
/system/bin/sh /system/etc/andr36oid-stickled-preset.sh "$cur" || exit 1

exit 0
