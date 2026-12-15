#!/system/bin/sh
# One bounded apply on a choice or at boot, never a resident polling helper.
# A keros chip keeps its proven presets. Otherwise use only a supported joypad
# RGB engine; its off mode cancels the PWM carrier and drives all pins low.
preset=$1
case "$preset" in 0|1|2|3|4|5|6|7|8|9) ;; *) exit 0 ;; esac
keros=/sys/class/leds/keros::ambient/brightness
if [ -e "$keros" ]; then
    printf '%s\n' "$preset" > "$keros"
    exit $?
fi
for dir in /sys/devices/platform/odroidgo3-joypad /sys/devices/platform/odroidgo3_joypad; do
    [ -r "$dir/led_mode" ] || continue
    read -r current < "$dir/led_mode"
    [ -n "$current" ] && [ "$current" != unsupported ] || continue
    # Stop first: no transient light or carrier while changing channels.
    printf 'off\n' > "$dir/led_mode" || exit 1
    mode=static
    case "$preset" in
        0) exit 0 ;;
        1) color=ff3030 ;;
        2) color=ffa500 ;;
        3) color=00c020 ;;
        4) color=00c8b0 ;;
        5) color=2060ff ;;
        6) color=e85cff ;;
        7) color=a0ffb0 ;;
        8) color=ff3030; mode=breathing ;;
        9) color=ff3030; mode=rainbow ;;
    esac
    printf '%s\n' "$color" > "$dir/led_color" || exit 1
    printf '%s\n' "$mode" > "$dir/led_mode"
    exit $?
done
