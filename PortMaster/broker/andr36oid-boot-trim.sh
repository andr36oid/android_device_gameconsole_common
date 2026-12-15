#!/system/bin/sh
# Keep the early trim and one delayed helper pass separate, including retries.
[ "$(/system/bin/getprop persist.andr36oid.boot_trim)" != 0 ] || exit 0

safe_to_trim() {
  [ "$(/system/bin/getprop persist.andr36oid.boot_trim)" != 0 ] || return 1
  for key in boot_deciding boot_pending; do
    [ "$(/system/bin/getprop sys.andr36oid.subsystem.$key)" != 1 ] || return 1
  done
  [ "$(/system/bin/getprop sys.andr36oid.subsystem.session)" != running ] || return 1
  [ "$(/system/bin/getprop init.svc.zygote)" = running ]
}

if [ ! -d /dev/.andr36oid-boot-trim-done ]; then
  /system/bin/sleep 60
  safe_to_trim || exit 0
  if /system/bin/timeout -k 1 3 /system/bin/cmd activity kill-all; then
    /system/bin/mkdir /dev/.andr36oid-boot-trim-done 2>/dev/null || :
  fi
fi

[ "$(/system/bin/getprop persist.andr36oid.boot_trim_helpers)" != 0 ] || exit 0
[ ! -d /dev/.andr36oid-boot-trim-helpers-done ] || exit 0
# Wait once until uptime 300, rather than polling or delaying every session return.
read -r uptime rest < /proc/uptime || exit 0
uptime=${uptime%%.*}
case "$uptime" in ''|*[!0-9]*) exit 0 ;; esac
[ "$uptime" -ge 300 ] || /system/bin/sleep "$((300 - uptime))" || exit 0
[ "$(/system/bin/getprop persist.andr36oid.boot_trim_helpers)" != 0 ] || exit 0
safe_to_trim || exit 0

home=$(/system/bin/timeout -k 1 3 /system/bin/cmd package resolve-activity \
  --brief --components --user 0 -a android.intent.action.MAIN \
  -c android.intent.category.HOME) || exit 0
case "$home" in
  */*) home=${home%%/*} ;;
  *) exit 0 ;;
esac
case "$home" in ''|android|com.android.settings|org.lineageos.setupwizard|*[!a-zA-Z0-9_.]*) exit 0 ;; esac

# Take one AMS snapshot. Besides the kernel adj, require AMS to call the process
# cached, with no visible activity, top/overlay UI, persistence or foreground service.
processes=$(/system/bin/timeout -k 1 5 /system/bin/dumpsys activity processes) || exit 0
candidates=$(printf '%s\n' "$processes" | /system/bin/awk -v home="$home" '
function emit() {
  if (pid && allowed && name != home && cached && state >= 16 && state <= 19 && !protected)
    print pid ":" name
}
/^[[:space:]]*\*(APP|PERS)\*/ {
  emit(); pid=0; allowed=0; cached=0; state=-1; protected=0
  line=$0
  if (!match(line, /ProcessRecord\{[^ ]+ [0-9]+:[^\/]+\//)) next
  line=substr(line, RSTART, RLENGTH); sub(/^ProcessRecord\{[^ ]+ /, "", line)
  split(line, fields, ":"); pid=fields[1]; name=substr(line, length(pid)+2); sub(/\/$/, "", name)
  allowed=(name ~ /^(org\.andr36oid\.(storagecare|savebackup|batterydetails|cpuoverclock|emmc|usbmode)|com\.android\.(permissioncontroller|externalstorage))$/)
}
/^[[:space:]]*cached=true([[:space:]]|$)/ { cached=1 }
/^[[:space:]]*curProcState=/ {
  value=$0; sub(/^.*curProcState=/, "", value); sub(/ .*/, "", value); state=value+0
}
/mHasForegroundServices=true|foregroundActivities=true|foregroundActivities=.*rep=true|hasTopUi=true|hasOverlayUi=true|persistent=true/ { protected=1 }
END { emit() }
') || exit 0
unset processes

process_start() {
  read -r stat < /proc/"$1"/stat || return 1
  # comm (field 2) may contain spaces or parentheses. Field 22 follows 19 tokens.
  stat=${stat##*) }
  set -- $stat
  [ "$#" -ge 20 ] || return 1
  printf '%s' "${20}"
}

for entry in $candidates; do
  pid=${entry%%:*}; name=${entry#*:}
  case "$pid" in ''|*[!0-9]*) continue ;; esac
  [ "$pid" -gt 1 ] || continue
  # An exact process name protects GameComfort even though helpers share its UID.
  IFS= read -r -d '' actual < /proc/"$pid"/cmdline || continue
  [ "$actual" = "$name" ] || continue
  start=$(process_start "$pid") || continue
  case "$start" in ''|*[!0-9]*) continue ;; esac
  read -r adj < /proc/"$pid"/oom_score_adj || continue
  case "$adj" in ''|*[!0-9]*) continue ;; esac
  [ "$adj" -ge 900 ] && [ "$adj" -le 1000 ] || continue
  # Recheck identity and adj immediately before signalling this PID, never its UID.
  [ "$start" = "$(process_start "$pid")" ] || continue
  IFS= read -r -d '' actual < /proc/"$pid"/cmdline || continue
  [ "$actual" = "$name" ] || continue
  read -r adj < /proc/"$pid"/oom_score_adj || continue
  case "$adj" in ''|*[!0-9]*) continue ;; esac
  [ "$adj" -ge 900 ] && [ "$adj" -le 1000 ] || continue
  /system/bin/kill -9 "$pid" 2>/dev/null || :
done
/system/bin/mkdir /dev/.andr36oid-boot-trim-helpers-done 2>/dev/null || :
