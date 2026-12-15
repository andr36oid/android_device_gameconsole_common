#!/system/bin/sh

log() { /system/bin/log -t andr36oid-sleep-check "$*"; }

persist() {
    local state=$1 tmp="$STATE/result.new"
    printf '%s %s %s\n' "$state" "$BOOT" "$KERNEL" > "$tmp" &&
        "$FS_HELPER" fsync "$tmp" && mv -f "$tmp" "$STATUS" &&
        "$FS_HELPER" fsync "$STATE"
}

arm_alarm() {
    printf '+5\n' > "$ALARMPATH" || return 1
    read -r armed < "$ALARMPATH" || return 1
}

disarm_alarm() {
    # Preserve an alarm that another owner replaced while we were suspended.
    [ "$(cat "$ALARMPATH" 2>/dev/null)" != "$armed" ] ||
        printf '0\n' > "$ALARMPATH"
}

suspend_once() { printf 'mem\n' > "$POWER/state"; }

mark_failed() {
    setprop persist.andr36oid.deep_sleep 0 || return 1
    persist failed && log "deep sleep disabled after the boot check failed"
}

run_boot_sleep_check() {
    local result previous_boot previous_kernel before after alarm_now armed=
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
    if suspend_once && read -r after < "$POWER/suspend_stats/success"; then
        case "$after" in
            ''|*[!0-9]*) : ;;
            *)
                if [ "$after" -gt "$before" ]; then
                    disarm_alarm
                    persist passed && log "RTC-protected deep sleep check passed"
                    return $?
                fi ;;
        esac
    fi
    disarm_alarm
    mark_failed
}

if [ "${A36_SLEEP_CHECK_SOURCE:-0}" = 1 ]; then return 0; fi

POWER=/sys/power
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
