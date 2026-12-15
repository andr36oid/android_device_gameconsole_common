#!/system/bin/sh
# cardremount: Android's core came back after a restart without a reboot. On the R36XX 12-14 that left both cards of
# the second slot "unmountable": the old mounts were still in place, vold could not make its mount points again, and
# the launcher saw 16 games instead of 14344. For each public volume vold calls unmountable whose old mount is still
# there and that no process uses: release the old layers (lazily) and let vold mount it again. Never formats or
# checks; a card in use is left alone and logged.
LOG=/data/misc/andr36oid-adbwatch.log
sleep 45
sm list-volumes public 2>/dev/null | while read -r id state uuid; do
  [ "$state" = unmountable ] || continue
  [ -n "$uuid" ] && grep -q " /mnt/media_rw/$uuid " /proc/mounts || continue
  busy=""
  for p in /proc/[0-9]*; do
    if ls -l "$p/fd" 2>/dev/null | grep -Eq "/$uuid(/|$)" || readlink "$p/cwd" 2>/dev/null | grep -Eq "/$uuid(/|$)"; then busy="${p#/proc/}"; break; fi
  done
  if [ -n "$busy" ]; then echo "$(date '+%F %T') cardremount: $uuid unmountable but used by pid $busy - left alone" >> "$LOG"; continue; fi
  # vold may have recovered or the card may have changed during the fd scan.
  sm list-volumes public 2>/dev/null | grep -Fxq "$id unmountable $uuid" || continue
  grep -Fq " /mnt/media_rw/$uuid " /proc/mounts || continue
  for m in /mnt/runtime/default/$uuid /storage/$uuid /mnt/runtime/read/$uuid /mnt/runtime/write/$uuid /mnt/runtime/full/$uuid /mnt/media_rw/$uuid; do
    grep -q " $m " /proc/mounts && umount -l "$m"
  done
  sm mount "$id"
  sleep 5
  echo "$(date '+%F %T') cardremount: $uuid ($id) was unmountable after the core restart, now $(sm list-volumes public | grep " $uuid" | cut -d' ' -f2)" >> "$LOG"
done
