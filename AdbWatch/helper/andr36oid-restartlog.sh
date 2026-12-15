#!/system/bin/sh
# restartlog: Android's core (zygote/system_server) is restarting without a reboot. On the R36XX 12-14 such a restart
# left adb off, and by the time anyone looked the 64 KB logs had been overwritten. Saves them at once: the kernel log
# and the crash/system/main logs, to /data/misc/andr36oid-restart/<time>.log (the last 5 kept). Reads only.
D=/data/misc/andr36oid-restart
mkdir -p $D
F=$D/$(date +%Y%m%d-%H%M%S).log
{
  echo "=== $(date '+%F %T') core restart (uptime $(cut -d' ' -f1 /proc/uptime) s), zygote=$(getprop init.svc.zygote) surfaceflinger=$(getprop init.svc.surfaceflinger)"
  echo "--- logcat crash"; logcat -d -v time -b crash 2>/dev/null | tail -200
  echo "--- logcat system+main (last 400)"; logcat -d -v time -b system,main 2>/dev/null | grep -v '/adbd ' | tail -400
  echo "--- dmesg (last 300 lines, register dumps left out)"; dmesg | grep -v -E '^\[[ 0-9.]+\] [0-9a-f]{4}\*? ' | tail -300
} > "$F" 2>&1
chmod 0644 "$F"
ls -1t $D/*.log 2>/dev/null | tail -n +6 | while read -r old; do rm -f "$old"; done
