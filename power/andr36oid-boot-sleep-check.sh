#!/system/bin/sh

log() { /system/bin/log -t andr36oid-sleep-check "$*"; }

persist() {
    local state=$1 tmp="$STATE/result.new"
    printf '%s %s %s\n' "$state" "$BOOT" "$KERNEL" > "$tmp" &&
        "$FS_HELPER" fsync "$tmp" && mv -f "$tmp" "$STATUS" &&
        "$FS_HELPER" fsync "$STATE"
}

arm_alarm() {
    # Falling asleep takes 2 to 3 s of it: with 5 s good consoles were asleep for 1.4 s, too short to count (2026-12-21)
    printf '+8\n' > "$ALARMPATH" || return 1
    read -r armed < "$ALARMPATH" || return 1
}

disarm_alarm() {
    # Preserve an alarm that another owner replaced while we were suspended.
    [ "$(cat "$ALARMPATH" 2>/dev/null)" != "$armed" ] ||
        printf '0\n' > "$ALARMPATH"
}

suspend_once() { printf 'mem\n' > "$POWER/state"; }

# suspend_stats/success also counts a deep sleep that comes straight back (5.10 with the CLUSTER
# wake bit: about 0.2 s asleep, our RTC alarm still pending, "Resume cause unknown"). Count it
# as slept after 2 s or more asleep, or once the RTC clock has reached our alarm (rtc-rk808 keeps
# showing a fired alarm, so an empty wakealarm is no sign).
slept_for_real() {
    local total= asleep= alarm now
    read -r total asleep < "${WAKEUP_REASONS:-/sys/kernel/wakeup_reasons}/last_suspend_time" 2>/dev/null
    case "${asleep%%.*}" in ''|*[!0-9]*) ;; *) [ "${asleep%%.*}" -lt 2 ] || return 0 ;; esac
    alarm=$(cat "$ALARMPATH" 2>/dev/null)
    now=$(cat "$RTC/since_epoch" 2>/dev/null)
    case "$alarm" in ''|*[!0-9]*) return 1 ;; esac
    case "$now" in ''|*[!0-9]*) return 1 ;; esac
    [ "$now" -ge "$alarm" ]
}

# "Wake by USB" (0x80) with a cable in: the cable itself ends every sleep at once, which says nothing about the console.
woken_by_cable() {
    local mask
    mask=$(wake_mask); mask=${mask%% *}
    case "$mask" in 0x*) [ $((mask & 0x80)) -ne 0 ] || return 1 ;; *) return 1 ;; esac
    cat "$SUPPLY"/*/online 2>/dev/null | grep -q 1
}

# Turned off by this check under an earlier kernel (the first version kept no marker), not by hand: look again. Without
# this one wrong or outdated verdict kept deep sleep off through every later update.
try_again() {
    local wait=0
    [ "$(getprop persist.andr36oid.deep_sleep)" = 0 ] || return 0
    # by hand: 0 with the switch, 2 with Light sleep in Kernel Tweaks
    case "$(getprop persist.andr36oid.deep_sleep_auto_off)" in 0|2) return 0 ;; esac
    setprop persist.andr36oid.deep_sleep 1 || return 0
    # init switches the kernel over
    while ! grep -Fq '[deep]' "$POWER/mem_sleep" && [ "$wait" -lt 5 ]; do sleep 1; wait=$((wait + 1)); done
    log "deep sleep on again to check it with this kernel"
}

wake_mask() { cat /sys/module/rockchip_pm_config/parameters/sleep_wakeup 2>/dev/null; }

mark_failed() {
    setprop persist.andr36oid.deep_sleep 0 || return 1
    # Says why on the Deep sleep switch (BatteryDetails), until it is switched on again (FINDINGS S11)
    setprop persist.andr36oid.deep_sleep_auto_off 1
    persist failed && log "deep sleep disabled after the boot check failed"
}

run_boot_sleep_check() {
    local result= previous_boot= previous_kernel= before after alarm_now armed= tries=0 short=0
    if [ -f "$STATUS" ] && read -r result previous_boot previous_kernel < "$STATUS" &&
        [ "$previous_kernel" = "$KERNEL" ]; then
        case "$result" in
            passed|failed) return 0 ;;
            pending)
                [ "$previous_boot" = "$BOOT" ] || mark_failed
                return $? ;;
        esac
    fi
    [ -n "$ALARMPATH" ] || return 0
    # The console would only go dark for a moment at every start with the cable in
    if woken_by_cable; then return 0; fi
    # Light sleep picked in Kernel Tweaks, which has not come to it yet (1 and crash: the tweaks are switched off)
    case "$(getprop persist.andr36oid.kt.sleep_type):$(getprop persist.andr36oid.kt.paused)" in
        s2idle:1|s2idle:crash) ;;
        s2idle:*) return 0 ;;
    esac
    [ "$result" != failed ] || try_again
    [ "$(getprop persist.andr36oid.deep_sleep)" != 0 ] || return 0
    grep -Fq '[deep]' "$POWER/mem_sleep" || return 0
    grep -Fq '[none]' "$POWER/pm_test" || return 0
    [ -r "$POWER/suspend_stats/success" ] && read -r before < "$POWER/suspend_stats/success" ||
        return 0
    case "$before" in ''|*[!0-9]*) return 0 ;; esac
    case "$(cat "$ALARMPATH" 2>/dev/null)" in ''|0) ;; *) return 0 ;; esac
    arm_alarm || return 0
    case "$armed" in ''|*[!0-9]*) return 0 ;; esac
    if ! persist pending; then disarm_alarm; return 1; fi
    # Journal writes can take time. Verify the alarm still belongs to this
    # probe and will fire in the future before entering suspend.
    alarm_now=$(cat "$RTC/since_epoch" 2>/dev/null)
    case "$alarm_now" in ''|*[!0-9]*) alarm_now=$armed ;; esac
    if [ "$armed" -le "$alarm_now" ] || [ "$(cat "$ALARMPATH")" != "$armed" ] ||
        [ -n "$(getprop sys.powerctl)" ]; then
        persist skipped
        disarm_alarm
        return 0
    fi
    while [ "$tries" -lt 5 ]; do
        tries=$((tries + 1))
        if suspend_once && read -r after < "$POWER/suspend_stats/success" &&
            case "$after" in ''|*[!0-9]*) false ;; *) [ "$after" -gt "$before" ] ;; esac; then
            before=$after
            if slept_for_real; then
                disarm_alarm
                setprop persist.andr36oid.deep_sleep_auto_off ''
                persist passed &&
                    log "RTC-protected deep sleep check passed (wake mask $(wake_mask))"
                return $?
            fi
            short=$((short + 1))
            log "deep sleep came straight back: $(cat "${WAKEUP_REASONS:-/sys/kernel/wakeup_reasons}/last_suspend_time" 2>/dev/null) s, wake mask $(wake_mask)"
            # One more go, in case another alarm woke it early by chance.
            [ "$short" -lt 2 ] || break
        else
            # The kernel would not go to sleep now, mostly because an app's alarm is due within 2 s: no word on deep sleep
            log "the kernel refused to sleep: $(cat "$POWER/suspend_stats/last_failed_dev" 2>/dev/null | head -n 1)"
            sleep 2
        fi
        disarm_alarm
        case "$(cat "$ALARMPATH" 2>/dev/null)" in ''|0) ;; *) break ;; esac
        arm_alarm || break
    done
    disarm_alarm
    if [ "$short" -lt 2 ] || woken_by_cable; then
        # Asked again at the next start
        persist skipped && log "no verdict on deep sleep this time"
        return 0
    fi
    mark_failed
}

if [ "${A36_SLEEP_CHECK_SOURCE:-0}" = 1 ]; then return 0; fi

POWER=/sys/power
SUPPLY=/sys/class/power_supply
STATE=/data/misc/andr36oid-sleep-check
STATUS=$STATE/result
FS_HELPER=/system/bin/andr36oid-erofs-support
[ -x "$FS_HELPER" ] || exit 0
mkdir -p -m 0700 "$STATE" || exit 1
BOOT=$(cat /proc/sys/kernel/random/boot_id) || exit 1
KERNEL=$(uname -rv) || exit 1

ALARMPATH=
# A new probe requires both a waking RTC and the independent sleep watchdog.
if [ -e /sys/module/andr36oid_sleep_wdt/parameters/status ] &&
    [ "$(getprop sys.andr36oid.subsystem.session)" != running ]; then
    for RTC in /sys/class/rtc/rtc*; do
        [ -w "$RTC/wakealarm" ] && [ -r "$RTC/since_epoch" ] || continue
        [ "$(cat "$RTC/device/power/wakeup" 2>/dev/null)" = enabled ] || continue
        ALARMPATH=$RTC/wakealarm
        break
    done
fi
run_boot_sleep_check
