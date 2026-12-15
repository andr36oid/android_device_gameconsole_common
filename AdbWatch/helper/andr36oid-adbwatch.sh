#!/system/bin/sh
# adbwatch: adb (and so Wi-Fi debugging on port 5555) just stopped after boot.
# Owner 2026-12-14: "something disabled wifi debugging again" -> "stop it from doing this crap".
# Seen on the R36XX 12-14: Android's core restarted (soft restart, 17:41 UTC), USB was left at sys.usb.config=none,
# init's own rule for none stopped adbd, and nothing started it again until the owner switched it on by hand.
# So: log what was set and the recent adb/USB lines, then, if debugging is still switched on and adb has not come
# back by itself (a USB mode switch restarts it within a second), bring it back. Debugging switched off by the user
# (adb_enabled 0) is left off.
LOG=/data/misc/andr36oid-adbwatch.log
log() { echo "$*" >> "$LOG"; }
{
  echo "=== $(date '+%F %T') adbd stopped (uptime $(cut -d' ' -f1 /proc/uptime) s)"
  echo "adb_enabled=$(settings get global adb_enabled) adb_wifi_enabled=$(settings get global adb_wifi_enabled)"
  echo "sys.usb.config=$(getprop sys.usb.config) persist.sys.usb.config=$(getprop persist.sys.usb.config) sys.usb.state=$(getprop sys.usb.state)"
  echo "service.adb.tcp.port=$(getprop service.adb.tcp.port) persist.adb.tcp.port=$(getprop persist.adb.tcp.port)"
  echo "system_server since: $(ps -A -o STIME,NAME 2>/dev/null | grep system_server)"
  echo "front: $(dumpsys activity activities 2>/dev/null | grep -m1 mResumedActivity)"
  logcat -d -v time -b main,system,events -t 3000 2>/dev/null | grep -v '/adbd ' \
    | grep -i -E 'adb|usbdevicemanager|usb_config|setEnabledFunctions|development_settings|SYSTEM_RESTART|Watchdog' | tail -40
} >> "$LOG" 2>&1
sleep 3
if [ "$(getprop init.svc.adbd)" = running ]; then
  log "adbd 3 s later: running again by itself"
elif [ "$(settings get global adb_enabled)" != 1 ]; then
  log "adbd 3 s later: stopped, debugging is switched off - left off"
else
  persist=$(getprop persist.sys.usb.config)
  case "$(getprop sys.usb.config)" in
    none|'')
      # the boot's own state: init.usb rules link the gadget and start adbd
      case "$persist" in *adb*) setprop sys.usb.config "$persist" ;; *) setprop sys.usb.config adb ;; esac
      log "adbd 3 s later: stopped with USB at none - USB set back to ${persist:-adb}" ;;
  esac
  sleep 2
  if [ "$(getprop init.svc.adbd)" != running ] && [ "$(settings get global adb_enabled)" = 1 ]; then
    setprop ctl.start adbd
    log "started adbd"
  fi
  sleep 2
  log "adbd now: $(getprop init.svc.adbd), sys.usb.config=$(getprop sys.usb.config)"
fi
# keep the last ~200 KB
[ "$(stat -c %s "$LOG" 2>/dev/null || echo 0)" -gt 204800 ] && tail -c 102400 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
chmod 0644 "$LOG"
