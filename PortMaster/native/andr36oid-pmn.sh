#!/system/bin/sh
# andr36oid native PortMaster runtime - broker.
#
# Runs one PortMaster port (or the PortMaster app) from Android without the
# subsystem: no systemd, no EmulationStation, no firmware boot. The port runs in
# a chroot of a Linux userland (glibc, SDL2 KMSDRM, the Linux Mali library,
# gptokeyb, bash) inside a private mount namespace and draws straight to KMS.
#
# Two ways to get the display, picked by PMN_MODE / persist.andr36oid.pmn.mode:
#   freeze  Android is frozen in place (SIGSTOP), the composer lends DRM master.
#           Nothing restarts. Needs the composer patch (vendor.hwc.lend_master=1).
#   down    The proven subsystem hand-over: stop zygote, SurfaceFlinger and the
#           composer, start them again afterwards. Works on every image.
#   auto    freeze when the composer can lend, else down.  (default)
#
# Usage (root):
#   andr36oid-pmn.sh run <port name | PM | /abs/path.sh>
#   andr36oid-pmn.sh run-vulkan <port name>
#   andr36oid-pmn.sh launch-prop      # init: reads sys.andr36oid.pmn.port
#   andr36oid-pmn.sh stop             # end a running session, restore Android
#   andr36oid-pmn.sh restore          # restore only (idempotent)
#   andr36oid-pmn.sh selftest         # chroot + environment check, display untouched
#   andr36oid-pmn.sh selftest audio   # take display/audio, verify two ALSA clients
#   andr36oid-pmn.sh selftest vulkan  # take display/GPU, verify PanVK
#   andr36oid-pmn.sh bars [seconds]   # display hand-over test with colour bars
#   andr36oid-pmn.sh status
#
# Shell rules for this file: Android mksh. Declare locals first, assign after
# (local x=$y word-splits here). No arrays, no [[ ]].

set -u
umask 022
PATH=/system/bin:/system/xbin:/vendor/bin
export PATH

STATE=${PMN_STATE:-/data/local/tmp/portmaster-native}
SELF=${PMN_SELF:-$0}
LIB=${PMN_LIB:-/system/etc/andr36oid-pmn}        # guest/ and shims live here
KMS=${PMN_KMS:-/system/bin/andr36oid-pmn-kms}
GUARD=${PMN_GUARD:-/system/bin/andr36oid-pmn-guard}
HWC=${PMN_HWC:-vendor.hwcomposer-2-1}
MNT=$STATE/mnt                                   # the guest root (overlay)
LOWER=$STATE/lower                               # read-only userland mount
LOG=$STATE/pmn.log
RESTORE_LOCK=$STATE/restore.flock
MAX_BOOT_WAIT=${PMN_BOOT_WAIT:-90}
PMN_TIMING=${PMN_TIMING:-$(getprop debug.andr36oid.pmn.timing)}
[ -x "$KMS" ] || KMS=$STATE/bin/pmn-kms          # adb test location
[ -x "$GUARD" ] || GUARD=$STATE/bin/pmn-guard
[ -d "$LIB/guest" ] || LIB=$STATE/runtime
PANVK_ROOT=${PMN_PANVK_ROOT:-$LIB/panvk}
. "${PMN_LEVELS_LIB:-/system/etc/andr36oid-levels.sh}"

mkdir -p "$STATE" 2>/dev/null
chmod 0755 "$STATE" 2>/dev/null

log() {
  local up idle
  IFS=' ' read -r up idle < /proc/uptime
  printf '%s %s\n' "$up" "$*" >> "$LOG"
  [ "${PMN_VERBOSE:-0}" != 1 ] || printf '%s %s\n' "$up" "$*" >&2
}
timing() {
  [ "$PMN_TIMING" = 1 ] || return 0
  local up rest
  read -r up rest < /proc/uptime
  printf '%s timing %s\n' "$up" "$*" >> "$LOG"
}
state() { setprop sys.andr36oid.pmn.state "$1" 2>/dev/null; printf '%s\n' "$1" > "$STATE/state"; }
fail() { log "FAIL: $*"; printf '%s\n' "$*" > "$STATE/last-error"; chmod 0644 "$STATE/last-error"; }

discard_previous_boot() {
  local old
  old=$(cat "$STATE/session.boot_id" 2>/dev/null) || return 0
  [ "$old" != "$(cat /proc/sys/kernel/random/boot_id)" ] || return 0
  # Never signal old PIDs or trigger another recovery reboot for this
  # journal. Keep the error and latch until a fresh session returns cleanly.
  if [ -d "$STATE/storage-reboot" ]; then
    log "restore: previous boot attempted storage recovery, continuing Android startup"
    rm -f "$STATE/storage-rearm"
  fi
  # A reboot has already released mounts, processes and GPU driver state.
  rm -f "$STATE/session.active" "$STATE/session.down" "$STATE/session.frozen" "$STATE/session.boot_id" \
        "$STATE/gpu.override" "$STATE/gpu.scheduler" "$STATE/gpu-assets.source" "$STATE/lower.loop" \
        "$STATE/guard.pid" "$STATE/inner.pid" "$STATE/inner.ns" "$STATE/inner.started" "$STATE/input-alias-dir-created" \
        "$STATE/audio.changed" "$STATE/audio.ready" "$STATE/abort" "$STATE/exit.low-memory" \
        "$STATE/guest.prepared" "$STATE/guest.go"
  rmdir "$STATE/lock" 2>/dev/null || true
}

# ---------------------------------------------------------------- processes --
# One "ps" pass; everything else is shell. Prints: pid ppid name
ps_table() { ps -A -o PID,PPID,NAME 2>/dev/null | sed 1d; }

pids_named() {
  local want pid ppid name
  want=$1
  ps_table | while read -r pid ppid name; do
    case "$name" in $want) echo "$pid" ;; esac
  done
}

# Everything forked from a zygote, split into system_server and the rest.
collect_android() {
  "$GUARD" --record-android-children "$STATE/frozen.system" "$STATE/frozen.apps"
}

remember_frozen() {
  case "$2" in ''|*[!0-9]*) return 1 ;; esac
  read_guard_start_time "$2" || return 1
  printf '%s %s\n' "$2" "$guard_proc_start" >> "$STATE/frozen.$1"
}

signal_file() {
  local sig file pid stamp
  sig=$1; file=$2
  [ -s "$file" ] || return 0
  while read -r pid stamp; do
    case "$pid:$stamp" in *[!0-9:]*|:*|*:) continue ;; esac
    read_guard_start_time "$pid" && [ "$guard_proc_start" = "$stamp" ] || continue
    kill "-$sig" "$pid" 2>/dev/null || :
  done < "$file"
  return 0
}

kill_guest() {
  local pid n ns stamp grace=1500
  if [ -f "$STATE/exit.low-memory" ]; then
    grace=8000
    log "freeze: giving the port up to eight seconds to save after SIGTERM"
  fi
  ns=
  if [ -s "$STATE/inner.ns" ]; then
    IFS= read -r ns < "$STATE/inner.ns"
    "$GUARD" --terminate-guest "$ns" "$grace" >> "$LOG"
    n=$?
  else
    n=0
  fi
  # A failed namespace setup can leave its starter before inner.ns is written.
  if [ -s "$STATE/inner.started" ]; then
    read -r pid stamp < "$STATE/inner.started"
    case "$pid:$stamp" in *[!0-9:]*|:*|*:) ;;
      *) if read_guard_start_time "$pid" && [ "$guard_proc_start" = "$stamp" ]; then
           kill -KILL "$pid" 2>/dev/null || :
         fi ;;
    esac
  fi
  [ "$n" = 0 ]
}

wait_svc() {
  local svc want n
  svc=$1; want=$2; n=0
  while [ "$n" -lt 100 ]; do
    case "$(getprop "init.svc.$svc")" in "$want") return 0 ;; '') [ "$want" = stopped ] && return 0 ;; esac
    sleep 0.1; n=$((n+1))
  done
  return 1
}

# ------------------------------------------------------------------ display --
freeze_policy_file() {
  local key
  key=$(printf '%s\n%s\n' "$2" "$1" | sha256sum) || return 1
  printf '%s/freeze-down/%s\n' "$STATE" "${key%% *}"
}

pick_mode() {
  local mode before mem closed hwcpid sfpid caught policy
  mode=${PMN_MODE:-$(getprop persist.andr36oid.pmn.mode)}
  case "${mode:-auto}" in freeze|auto) ;; *) echo down; return ;; esac
  [ "${PMN_GPU:-}" != panvk ] || { echo down; return; }
  if [ -n "${1:-}" ] && policy=$(freeze_policy_file "$1" "$2") && [ -f "$policy" ]; then
    log "freeze: previously stopped for low memory, using down"
    echo down
    return
  fi
  case "$(uname -r)" in 5.10.*) ;; *) echo down; return ;; esac
  hwcpid=$(getprop "init.svc_debug_pid.$HWC")
  sfpid=$(getprop init.svc_debug_pid.surfaceflinger)
  [ -n "$hwcpid" ] && [ -n "$sfpid" ] && [ "$hwcpid" != "$sfpid" ] || { echo down; return; }
  caught=$(awk '$1 == "SigCgt:" {print substr($2, length($2)-2)}' "/proc/$hwcpid/status" 2>/dev/null)
  if [ "$(getprop vendor.hwc.lend_master)" = 1 ] && [ -x "$KMS" ] &&
     [ -n "$caught" ] && [ "$((16#$caught & 0xa00))" -eq 2560 ] &&
     awk -v pid="$hwcpid" '$2 == pid && $4 == "y" {found=1} END {exit !found}' \
       /sys/kernel/debug/dri/0/clients 2>/dev/null && pcm_closed; then
    before=$(awk '$1 == "MemAvailable:" {print $2}' /proc/meminfo)
    closed=disabled
    if [ "$(getprop persist.andr36oid.subsystem.close_apps_for_freeze)" != 0 ]; then
      timing close-apps.begin
      closed=$(timeout -k 1 7 content call --uri content://org.andr36oid.gamecomfort.launcher \
          --method close-apps-for-port 2>>"$LOG" | sed -n 's/^Result: Bundle\[{closed=\([0-9][0-9]*\)}\]$/\1/p')
      if [ -z "$closed" ]; then
        log "freeze: Close background apps was unavailable"
        echo down
        return
      fi
      [ "$closed" = 0 ] || sleep 0.2
      timing close-apps.end
    fi
    # Charge the prepared namespace's memory before admitting a frozen session.
    if [ "${3:-0}" = 1 ] && [ ! -f "$STATE/guest.prepared" ] &&
       ! "$GUARD" --wait-stage "$STATE/guest.prepared" "$STATE/abort" 6000; then
      echo down
      return
    fi
    mem=$(awk '$1 == "MemAvailable:" {print $2}' /proc/meminfo)
    log "freeze: background apps closed=$closed MemAvailable before=${before:-unknown} after=${mem:-unknown} KiB"
    # Use the kernel's available-memory estimate. SwapFree is logical capacity;
    # adding it would count zram's compressed backing memory as free RAM.
    # The larger measured launch used 270 MiB with Android stopped in place.
    if [ "${mem:-0}" -lt 491520 ] || ! pcm_closed; then
      log "freeze: down fallback: insufficient available memory or Android PCM busy"
      echo down
      return
    fi
    echo freeze
  else
    log "freeze: composer or PCM unavailable"
    echo down
  fi
}

wait_master_free() {
  local n
  n=0
  until "$KMS" check >/dev/null 2>&1; do
    n=$((n+1)); [ "$n" -lt 30 ] || return 1
    sleep 0.1
  done
}

pcm_closed() {
  local f pcm_status
  for f in /proc/asound/card*/pcm*p/sub*/status; do
    [ -r "$f" ] || continue
    IFS= read -r pcm_status < "$f" && [ "$pcm_status" = closed ] || return 1
  done
  return 0
}

enter_freeze() {
  local hwcpid sfpid sysstop stamp
  # An unpatched composer has no handler for the lend signals and would die.
  [ "$(getprop vendor.hwc.lend_master)" = 1 ] || { fail "this composer cannot lend the display; use mode down"; return 1; }
  hwcpid=$(getprop "init.svc_debug_pid.$HWC")
  sfpid=$(getprop init.svc_debug_pid.surfaceflinger)
  [ -n "$hwcpid" ] && [ -n "$sfpid" ] || { fail "composer or SurfaceFlinger not running"; return 1; }
  rm -f "$STATE/frozen.hwc" "$STATE/frozen.sf" "$STATE/frozen.audio" "$STATE/frozen.lent"
  remember_frozen hwc "$hwcpid" && remember_frozen sf "$sfpid" || return 1
  "$KMS" save "$STATE/kms.save" >> "$LOG" 2>&1 || { fail "could not read the display state"; return 1; }
  pcm_closed || { fail "Android still owns the playback PCM"; return 1; }
  timing freeze.collect.begin
  collect_android || return 1
  timing freeze.collect.end
  read -r sysstop stamp < "$STATE/frozen.system" || return 1
  remember_frozen audio "$(getprop init.svc_debug_pid.audioserver)" || return 1
  cut -d. -f1 /proc/uptime > "$STATE/frozen.since" || return 1
  : > "$STATE/session.frozen"
  # system_server first: it must not start timers against stopped apps.
  signal_file STOP "$STATE/frozen.system"
  timing freeze.system-stopped
  signal_file STOP "$STATE/frozen.apps"
  timing freeze.apps-stopped
  signal_file STOP "$STATE/frozen.sf"
  timing freeze.sf-stopped
  signal_file STOP "$STATE/frozen.audio"
  if ! wait_stopped "$sysstop" || ! wait_stopped "$sfpid" || ! pcm_closed; then
    fail "framework or audio did not quiesce"
    return 1
  fi
  # Journal the request before the ioctl so the guardian can retake master.
  : > "$STATE/frozen.lent"
  timing freeze.lend.begin
  signal_file USR1 "$STATE/frozen.hwc"
  if ! wait_master_free; then fail "composer did not lend the display"; return 1; fi
  timing freeze.master-free
  signal_file STOP "$STATE/frozen.hwc"
  wait_stopped "$hwcpid" || { fail "composer did not stop"; return 1; }
  log "freeze: android stopped in place, display lent"
}

wait_stopped() {
  local n=0
  while [ "$n" -lt 15 ]; do
    grep -q '^State:[[:space:]]*T' "/proc/$1/status" 2>/dev/null && return 0
    n=$((n + 1))
    sleep 0.02
  done
  return 1
}

leave_freeze() {
  local hwcpid stamp system system_stamp n=0 master=0
  read -r system system_stamp < "$STATE/frozen.system" || return 1
  read -r hwcpid stamp < "$STATE/frozen.hwc" || return 1
  timing freeze.display-restore.begin
  if [ -f "$STATE/frozen.lent" ] && [ -s "$STATE/kms.save" ]; then
    timeout -k 1 4 "$KMS" restore "$STATE/kms.save" 0 >> "$LOG" 2>&1 || :
  fi
  timing freeze.display-restore.end
  signal_file CONT "$STATE/frozen.hwc"
  if [ -f "$STATE/frozen.lent" ]; then
    signal_file USR2 "$STATE/frozen.hwc"
  fi
  while [ "$n" -lt 25 ]; do
    if awk -v pid="$hwcpid" '$2 == pid && $4 == "y" {found=1} END {exit !found}' \
        /sys/kernel/debug/dri/0/clients; then master=1; break; fi
    n=$((n + 1))
    sleep 0.02
  done
  timing freeze.master-back
  signal_file CONT "$STATE/frozen.sf"
  signal_file CONT "$STATE/frozen.audio"
  signal_file CONT "$STATE/frozen.apps"
  signal_file CONT "$STATE/frozen.system"
  timing freeze.thaw-done
  rm -f "$STATE/session.frozen" "$STATE/frozen.lent" "$STATE/frozen.since"
  if [ "$master" = 1 ] && [ "$(guard_start_time "$hwcpid")" = "$stamp" ] &&
     [ "$(guard_start_time "$system")" = "$system_stamp" ] &&
     timeout -k 1 2 service call SurfaceFlinger 1004 >/dev/null 2>&1; then
    timing freeze.sf-responsive
    log "freeze: android resumed and compositor owns DRM"
    return 0
  fi
  log "freeze: resume check failed, restarting the framework"
  return 1
}

enter_down() {
  local svc
  : > "$STATE/session.down"
  for svc in zygote zygote_secondary audioserver; do
    case "$(getprop "init.svc.$svc")" in ''|stopped) ;; *) stop "$svc" ;; esac
  done
  for svc in zygote zygote_secondary audioserver; do wait_svc "$svc" stopped || log "$svc slow to stop"; done
  timing down.zygote-and-audio-stopped
  stop surfaceflinger; wait_svc surfaceflinger stopped || { fail "SurfaceFlinger did not stop"; return 1; }
  timing down.sf-stopped
  setprop ctl.stop "$HWC"; wait_svc "$HWC" stopped || { fail "composer did not stop"; return 1; }
  timing down.composer-stopped
  if [ -x "$KMS" ]; then
    wait_master_free || { fail "display still owned after stopping the composer"; return 1; }
  elif [ -x /system/bin/andr36oid-guest ]; then
    /system/bin/andr36oid-guest --check-drm || sleep 1
  else
    sleep 1
  fi
  log "down: framework and composer stopped"
}

# The image sits on the games card. While it stays mounted vold cannot unmount
# the card, and after a framework restart the card comes back "unmountable".
release_lower() {
  local loopdev
  if grep -Fq " $LOWER " /proc/mounts; then
    umount "$LOWER" 2>/dev/null || umount -l "$LOWER" 2>/dev/null || return 1
  fi
  [ -s "$STATE/lower.loop" ] || return 0
  read -r loopdev < "$STATE/lower.loop"
  losetup -d "$loopdev" 2>/dev/null
  rm -f "$STATE/lower.loop" /data/local/tmp/pmn.img
}

release_session_lower() {
  timing restore.lower-release.begin
  release_lower || log "restore: lower userland could not be released"
  timing restore.lower-released
}

restart_net() {
  local svc
  for svc in netd wificond; do
    case "$(getprop "init.svc.$svc")" in
      running) stop "$svc"; wait_svc "$svc" stopped || log "$svc slow to stop"; start "$svc" ;;
    esac
  done
  wait_svc netd running || log "netd slow to start"
}

# Android resets every public volume on a framework restart. Once the
# guest and our lower bind are gone, let the subsystem release its card
# binds before the boot-time scan and game list sync can take the locks.
# Called with restore.flock. The latch lives on /data across reboots. Only
# a later clean session rearms it, never an init/guardian recovery retry.
storage_reboot() {
  local reason ns
  reason=$1
  ns=$(cat "$STATE/inner.ns" 2>/dev/null) || ns=
  fail "restore: $reason"
  log "restore: remaining namespace=${ns:-none} prestaged=$(getprop sys.andr36oid.subsystem.prestaged)"
  timeout -k 1 4 /system/bin/andr36oid-direct mounts holders "$ns" "$MNT" >>"$LOG" 2>&1 ||
    log "restore: incomplete storage holder snapshot"
  if ! mkdir -m 0700 "$STATE/storage-reboot" 2>/dev/null; then
    log "restore: already attempted storage reboot or latch unavailable, no second reboot"
    # A same-boot guardian may race the requested reboot. Leave its
    # journal intact. After boot, allow Android to start normally.
    [ -n "$(getprop sys.powerctl)" ] && return 0
    return 1
  fi
  log "restore: storage held, requesting one recovery reboot"
  if setprop sys.powerctl reboot; then return 0; fi
  log "restore: reboot request failed, no repeat"
  return 1
}

release_ready_stage() {
  local attempt=1
  [ "$(getprop sys.andr36oid.subsystem.prestaged)" = 1 ] || return 0
  while [ "$attempt" -le 3 ]; do
    if timeout -k 1 5 /system/bin/sh /system/etc/andr36oid-subsystem.sh unstage >>"$LOG" 2>&1 &&
       [ "$(getprop sys.andr36oid.subsystem.prestaged)" = 0 ]; then
      log "restore: subsystem mounts released on attempt $attempt"
      return 0
    fi
    [ "$attempt" -lt 3 ] || break
    sleep 0.5
    attempt=$((attempt + 1))
  done
  [ "$(getprop sys.andr36oid.subsystem.prestaged)" = 1 ] || return 0
  if storage_reboot "subsystem mounts still pending after $attempt attempts"; then return 77; fi
  STORAGE_RECOVERY_FAILED=1
  return 0
}

leave_down() {
  release_ready_stage || return 77
  setprop ctl.start "$HWC"; wait_svc "$HWC" running || log "composer slow to start"
  timing down.composer-started
  start surfaceflinger
  start audioserver
  timing down.sf-audio-start-requested
  # init restarts netd and wificond with every zygote restart. A new
  # system_server on the old netd never gets a default network: Wi-Fi reads
  # "connected, no internet" until the next reboot.
  restart_net
  timing down.network-restarted
  start zygote; start zygote_secondary 2>/dev/null
  rm -f "$STATE/session.down"
  log "down: framework start requested"
}

# Last rung before a reboot: a full soft restart of the display stack.
framework_restart() {
  local n
  signal_file CONT "$STATE/frozen.apps"; signal_file CONT "$STATE/frozen.system"
  signal_file CONT "$STATE/frozen.audio"; signal_file CONT "$STATE/frozen.sf"; signal_file CONT "$STATE/frozen.hwc"
  stop zygote; stop zygote_secondary 2>/dev/null; stop surfaceflinger
  wait_svc surfaceflinger stopped
  setprop ctl.stop "$HWC"; wait_svc "$HWC" stopped
  leave_down || return 77
  n=0
  while [ "$n" -lt "$MAX_BOOT_WAIT" ]; do
    [ -n "$(pids_named system_server)" ] && return 0
    sleep 1; n=$((n+1))
  done
  return 1
}

# -------------------------------------------------------------------- audio --
audio_prepare() {
  /system/bin/andr36oid-guest --capture-mixer > "$STATE/audio.mixer.tmp" 2>>"$LOG" || return 1
  timing prepare.mixer
  levels_music_plan > "$STATE/audio.plan" || return 1
  mv "$STATE/audio.mixer.tmp" "$STATE/audio.mixer" || return 1
  timing prepare.audio-plan
}

audio_leave() {
  local path left right master control value tab
  [ -s "$STATE/audio.mixer" ] && [ -f "$STATE/audio.changed" ] || return 0
  path=; left=; right=; master=
  tab=$(printf '\t')
  while IFS="$tab" read -r control value; do
    case "$control" in
      'Playback Path') path=$value ;;
      'Master Playback Volume') read -r left right <<EOF
$value
EOF
        ;;
      'Playback Hardware Master Switch') master=$value ;;
    esac
  done < "$STATE/audio.mixer"
  "$GUARD" --restore-audio "$path" "$left" "$right" "$master" || return 1
  /system/bin/andr36oid-guest --capture-mixer > "$STATE/audio.restored" 2>>"$LOG" || return 1
  cmp -s "$STATE/audio.mixer" "$STATE/audio.restored" || return 1
  log "audio: restored the Android mixer snapshot"
}

# ------------------------------------------------------------------ restore --
enter_panvk() (
  flock -x 9 || return 1
  [ -f "$STATE/session.active" ] && [ ! -s "$STATE/abort" ] || return 1
  /system/bin/sh "$LIB/pmn-gpu.sh" enter "$STATE" >> "$LOG" 2>&1
) 9>>"$RESTORE_LOCK"

# Idempotent. Called from the normal exit, the guardian, "stop" and "restore".
restore() (
  local mode frozen guard_stop rc STORAGE_RECOVERY_FAILED=0
  # The broker, guardian and init can all enter recovery. Hold the same
  # file lock through the driver switch and the restart of Android services.
  if ! flock -x 9; then
    log "restore: could not lock recovery, rebooting"
    setprop sys.powerctl reboot
    return 1
  fi
  discard_previous_boot
  [ -z "${1:-}" ] || [ "$(cat "$STATE/session.active" 2>/dev/null)" = "$1" ] || return 0
  [ -f "$STATE/session.active" ] || [ -f "$STATE/session.frozen" ] || [ -f "$STATE/session.down" ] || return 0
  state returning
  log "restore: begin"
  (stop_guard; timing restore.guard-stopped) &
  guard_stop=$!
  if ! kill_guest && ! kill_guest; then
    # A surviving namespace still has its card mounts. Keep recovery state
    # and take the existing last resort instead of racing vold's reset.
    if storage_reboot "guest namespace survived two cleanup attempts"; then return 1; fi
    STORAGE_RECOVERY_FAILED=1
  fi
  timing restore.guest-cleared
  wait "$guard_stop"
  if [ -f "$STATE/session.down" ] || [ -f "$STATE/session.frozen" ]; then
    if [ ! -f "$STATE/levels.sampled" ]; then
      levels_capture_brightness && : > "$STATE/levels.sampled"
    fi
    levels_restore_backlight || log "restore: backlight restore failed"
  fi
  if [ -f "$STATE/input-alias-dir-created" ]; then
    rmdir /dev/input/by-path 2>/dev/null || log "restore: input alias directory still in use"
    rm -f "$STATE/input-alias-dir-created"
  fi
  audio_leave >> "$LOG" 2>&1 || log "restore: audio mixer readback differs from Android snapshot"
  timing restore.android-mixer
  rm -f "$STATE/audio.changed" "$STATE/audio.ready"
  frozen=0
  [ ! -f "$STATE/session.frozen" ] || frozen=1
  if [ "$frozen" = 0 ] || [ -f "$STATE/gpu.override" ]; then
    release_session_lower
  fi
  if [ -f "$STATE/gpu.override" ] &&
     ! /system/bin/sh "$LIB/pmn-gpu.sh" exit "$STATE" >> "$LOG" 2>&1; then
    log "restore: kbase recovery failed, rebooting"
    setprop sys.powerctl reboot
    return 1
  fi
  mode=$(cat "$STATE/session.mode" 2>/dev/null)
  if [ "$frozen" = 1 ]; then
    if leave_freeze; then
      release_session_lower
    else
      release_session_lower
      framework_restart || {
        rc=$?
        [ "$rc" != 77 ] || return 1
        if [ -d "$STATE/storage-reboot" ]; then
          fail "restore: framework slow after recovery, no repeat reboot"
          STORAGE_RECOVERY_FAILED=1
        else
          log "restore: framework did not return, rebooting"; setprop sys.powerctl reboot
        fi
      }
    fi
  elif [ -f "$STATE/session.down" ]; then
    leave_down || return 1
  elif [ "$mode" = freeze ]; then
    # Aborted between freeze steps: make sure nothing stays stopped.
    signal_file CONT "$STATE/frozen.hwc"; signal_file CONT "$STATE/frozen.sf"
    signal_file CONT "$STATE/frozen.audio"; signal_file CONT "$STATE/frozen.apps"; signal_file CONT "$STATE/frozen.system"
  fi
  levels_wait_apply "$MAX_BOOT_WAIT" || log "restore: Android level update timed out"
  timing restore.levels-applied
  { echo andr36oid-pmn > /sys/power/wake_unlock; } 2>/dev/null
  rm -f "$STATE/session.active" "$STATE/session.boot_id" "$STATE/gpu-assets.source" \
        "$STATE/inner.pid" "$STATE/inner.ns" "$STATE/inner.started" "$STATE/abort" "$STATE/exit.low-memory" \
        "$STATE/guest.prepared" "$STATE/guest.go"
  if [ "$STORAGE_RECOVERY_FAILED" = 0 ] && [ -f "$STATE/storage-rearm" ]; then
    rmdir "$STATE/storage-reboot" 2>/dev/null || :
    rm -f "$STATE/storage-rearm"
  fi
  setprop sys.andr36oid.ports_changed 1 2>/dev/null
  state idle
  log "restore: done"
) 9>>"$RESTORE_LOCK"

# Detached watcher: restores Android if the broker dies without doing it.
arm_guardian() {
  local me
  me=$$
  (
    trap '' HUP INT TERM PIPE
    while kill -0 "$me" 2>/dev/null; do sleep 1; done
    [ "$(cat "$STATE/session.active" 2>/dev/null)" = "$me" ] || exit 0
    echo "guardian: broker gone with a live session" >> "$LOG"
    PMN_STATE="$STATE" /system/bin/sh "$SELF" restore "$me"
  ) </dev/null >/dev/null 2>&1 &
}

# ----------------------------------------------------------- guest root fs ---
# Where the Linux userland comes from, first match wins:
#   $STATE/rootfs.conf  "dir=/path"  or  "image=/path offset=BYTES fstype=ext4"
#   $STATE/rootfs/      an unpacked tree
#   the subsystem's prestaged dArkOSen root
mount_lower() {
  local dir image offset fstype line loopdev resolved transport
  dir=; image=; offset=0; fstype=; transport=file
  if grep -q " $LOWER " /proc/mounts; then return 0; fi
  if [ -r "$STATE/rootfs.conf" ]; then
    while read -r line; do
      case "$line" in
        dir=*) dir=${line#dir=} ;;
        image=*) image=${line#image=}; image=${image%% offset=*}
          case "$line" in *" offset="*) offset=${line##* offset=}; offset=${offset%% *} ;; esac
          case "$line" in *" fstype="*) fstype=${line##* fstype=}; fstype=${fstype%% *} ;; esac ;;
      esac
    done < "$STATE/rootfs.conf"
  fi
  if [ -z "$dir" ] && [ -z "$image" ]; then
    if [ -e "$STATE/rootfs/usr/bin/env" ]; then dir=$STATE/rootfs
    elif [ -f /data/local/tmp/portmaster/prestage.ready ] && [ -e /data/local/tmp/darkfull/usr/bin/env ]; then dir=/data/local/tmp/darkfull
    elif [ -e /data/local/tmp/darkfull/usr/bin/env ]; then dir=/data/local/tmp/darkfull
    elif resolved=$(timeout -k 1 12 /system/bin/sh /system/etc/andr36oid-subsystem.sh native-root 2>>"$LOG"); then
      IFS="$(printf '\t')" read -r transport fstype offset image <<EOF
$resolved
EOF
    else
      # The subsystem's own images on the games card: single-filesystem images
      # at offset 0 (EROFS or ext4). dArkOS first, as in the subsystem.
      for line in darkos.img darkosre.img darkosen.erofs.img; do
        for image in /mnt/media_rw/*/subsystem/darkosen/$line /mnt/media_rw/*/subsystem/*/$line; do [ -f "$image" ] && break 2; done
        image=
      done
    fi
  fi
  mkdir -p "$LOWER"
  if [ -n "$dir" ]; then
    [ -e "$dir/usr/bin/env" ] || { fail "no Linux userland in $dir"; return 1; }
    mount -o bind,ro "$dir" "$LOWER" || { fail "could not bind $dir"; return 1; }
    mount -o remount,bind,ro "$LOWER" 2>/dev/null
    log "userland: directory $dir"
    return 0
  fi
  if [ "$transport" = partition ]; then
    [ "$fstype" = erofs ] && [ -b "$image" ] &&
      mount -t erofs -o ro "$image" "$LOWER" || return 1
    [ -e "$LOWER/usr/bin/env" ] || { umount "$LOWER"; return 1; }
    log "userland: subsystem partition $image"
    return 0
  fi
  [ -f "$image" ] || { fail "no Linux userland found (see DESIGN.md, 'Where the userland comes from')"; return 1; }
  # losetup refuses backing paths over 64 bytes on this kernel: use a short link.
  ln -sf "$image" /data/local/tmp/pmn.img
  loopdev=$(losetup -f) || { fail "no free loop device"; return 1; }
  losetup -r -o "$offset" "$loopdev" /data/local/tmp/pmn.img || { fail "losetup failed for $image"; return 1; }
  echo "$loopdev" > "$STATE/lower.loop"
  if [ -n "$fstype" ]; then mount -t "$fstype" -o ro "$loopdev" "$LOWER"
  else mount -t ext4 -o ro,noload "$loopdev" "$LOWER" 2>/dev/null || mount -t erofs -o ro "$loopdev" "$LOWER" 2>/dev/null ||
       mount -t squashfs -o ro "$loopdev" "$LOWER" 2>/dev/null || mount -t btrfs -o ro "$loopdev" "$LOWER"
  fi || { losetup -d "$loopdev"; rm -f "$STATE/lower.loop"; fail "could not mount $image"; return 1; }
  [ -e "$LOWER/usr/bin/env" ] || { fail "$image holds no Linux userland"; return 1; }
  log "userland: image $image offset $offset on $loopdev"
}

games_source() (
  # Serialize the initial snapshot with settings replacement. Once this
  # lock is released the live PMN session lock excludes further edits.
  # The preparation of a game system after a boot holds it for up to 20 s.
  tries=0
  until flock -n 8 8>&8; do
    tries=$((tries + 1))
    [ "$tries" -le 80 ] && [ ! -e "$STATE/abort" ] || { echo "Games storage busy"; return 1; }
    sleep 0.5
  done
  [ "$tries" = 0 ] || log "waited for games storage: $tries half seconds"
  /system/bin/andr36oid-direct mounts primary "$1" "$STATE" 2>>"$LOG"
) 8>/data/misc/andr36oid-subsystem/operation.lock

# The built-in pad as PortMaster's control.txt looks for it.
link_pad() {
  local dev name node kind
  for dev in /sys/class/input/event*; do
    name=$(cat "$dev/device/name" 2>/dev/null)
    case "$name" in
      *[Gg]amepad*|*[Jj]oypad*|*GO-Super*|*GO-Advance*|*odroidgo*) ;;
      *) continue ;;
    esac
    node=${dev##*/}
    kind=odroidgo3
    case "$name" in *GO-Advance*|*odroidgo2*) kind=odroidgo2 ;; esac
    ln -sf "../$node" "$MNT/dev/input/by-path/platform-$kind-joypad-event-joystick"
    echo "$name" > "$MNT/run/pmn/pad-name"
    log "pad: $name ($node) as $kind"
    return 0
  done
  log "pad: built-in gamepad not found by name; ports fall back to SDL detection"
}

# Runs inside the private mount namespace (see run_guest).
inner() {
  local port games n up gpu assets mode
  port=$1
  timing inner.namespace.begin
  echo $$ > "$STATE/inner.pid"
  read_guard_start_time "$$" && printf '%s %s\n' "$$" "$guard_proc_start" > "$STATE/inner.started"
  readlink /proc/self/ns/mnt > "$STATE/inner.ns"
  [ "$(cat "$STATE/inner.ns")" != "$(readlink /proc/1/ns/mnt)" ] || { fail "no private mount namespace"; return 70; }
  # Android's root mount is shared: cut propagation before mounting anything.
  mount --make-rprivate / 2>/dev/null || mount -o rprivate none / 2>/dev/null
  if grep -q '^[0-9]* [0-9]* [0-9:]* / / [^-]*shared:' /proc/self/mountinfo; then
    fail "mount namespace is not private; refusing to mount"; return 70
  fi
  timing inner.overlay-end
  mkdir -p "$MNT" "$STATE/upper" "$STATE/work"
  if ! mount -t overlay overlay -o "lowerdir=$LOWER,upperdir=$STATE/upper,workdir=$STATE/work" "$MNT" 2>>"$LOG"; then
    log "overlay unavailable; read-only root with a private home"
    mount -o bind "$LOWER" "$MNT" || { fail "could not bind the userland"; return 71; }
    mkdir -p "$STATE/home"
    for n in home/ark root; do [ -d "$MNT/$n" ] && mount -o bind "$STATE/home" "$MNT/$n"; done
    mount -t tmpfs -o mode=0755 tmpfs "$MNT/var" 2>/dev/null
  fi
  mount -t proc proc "$MNT/proc" || return 72
  mount -o rbind /sys "$MNT/sys" || return 72
  mount -t tmpfs -o mode=0755,size=4m tmpfs "$MNT/dev" || return 72
  mount -t tmpfs -o mode=0755,size=16m,exec tmpfs "$MNT/run" || return 72
  mount -t tmpfs -o mode=1777,size=64m,exec tmpfs "$MNT/tmp" || return 72
  mkdir -p "$MNT/dev/shm" "$MNT/dev/pts" "$MNT/dev/input" "$MNT/dev/snd" "$MNT/dev/dri" \
           "$MNT/run/pmn/bin" "$MNT/run/pmn/shims" "$MNT/run/user/0" "$MNT/run/lock" "$MNT/tmp/alsa"
  mount -t tmpfs -o mode=1777,size=64m tmpfs "$MNT/dev/shm"
  mount -t devpts -o gid=5,mode=620 devpts "$MNT/dev/pts" 2>/dev/null
  "$GUARD" --prepare-devices "$MNT/dev" "$STATE/input-alias-dir-created" ||
    { fail "could not prepare guest devices and live input"; return 72; }
  link_pad
  timing inner.devices-and-input
  # Re-resolve after unshare and compare to the validated source used for
  # the port check. All card binds die with this private namespace.
  if ! games=$(/system/bin/andr36oid-direct mounts private "$MNT" "$STATE" 2>>"$LOG"); then
    fail "${games:-games storage changed}"; return 73
  fi
  if [ -d "$MNT/roms/tools" ] && [ -d "$MNT/opt/system/Tools" ]; then mount -o bind "$MNT/roms/tools" "$MNT/opt/system/Tools"; fi
  cp -r "$LIB/guest/." "$MNT/run/pmn/" || { fail "guest files missing in $LIB/guest"; return 74; }
  chmod -R 0755 "$MNT/run/pmn"
  timing inner.guest-files
  gpu=kbase
  if [ -s "$STATE/gpu-assets.source" ]; then
    read -r assets < "$STATE/gpu-assets.source"
    mkdir -p "$MNT/run/pmn-vulkan" && mount -o bind "$assets" "$MNT/run/pmn-vulkan" || return 74
    gpu=panvk
  fi
  cp /system/etc/hosts "$MNT/run/pmn/hosts" 2>/dev/null
  up=$(getprop net.dns1); [ -z "$up" ] || echo "nameserver $up" > "$MNT/run/pmn/resolv.conf"
  [ -x "$MNT/bin/bash" ] || [ -x "$MNT/usr/bin/bash" ] || { fail "the userland has no bash"; return 75; }
  cd /
  if [ "${2:-}" = prepare ]; then
    timing inner.prepared
    : > "$STATE/guest.prepared"
    "$GUARD" --wait-stage "$STATE/guest.go" "$STATE/abort" 20000 || return 76
  fi
  # Frozen Android must survive memory pressure from the guest.
  IFS= read -r mode < "$STATE/session.mode" || return 76
  if [ "$mode" = freeze ]; then
    echo 300 > /proc/self/oom_score_adj 2>/dev/null
  else
    echo -800 > /proc/self/oom_score_adj 2>/dev/null
  fi
  timing inner.chroot-exec
  exec chroot "$MNT" /usr/bin/env -i PMN_PORT="$port" PMN_MODE_SELFTEST="${PMN_SELFTEST:-0}" PMN_MODE_GPU="$gpu" \
    PMN_RATE="$(getprop persist.andr36oid.subsystem.rate)" PMN_TIMING="$PMN_TIMING" TERM=linux \
    /bin/bash /run/pmn/pmn-guest-init.sh >> "$STATE/port.log" 2>&1
}

run_guest() {
  : > "$STATE/port.log"
  chmod 0644 "$STATE/port.log"
  rm -f "$STATE/inner.ns" "$STATE/inner.started" "$STATE/guest.prepared" "$STATE/guest.go"
  unshare -m /system/bin/sh "$SELF" __inner "$1" "${2:-}" &
  GUEST_PID=$!
}

battery_low() {
  local cap st
  cap=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null); st=$(cat /sys/class/power_supply/battery/status 2>/dev/null)
  case "$cap" in ''|*[!0-9]*) return 1 ;; esac
  [ "$cap" -le 3 ] && [ "$st" = Discharging ]
}

read_guard_start_time() {
  local stat
  IFS= read -r stat 2>/dev/null < "/proc/$1/stat" || return 1
  # Discard pid and comm together. The kernel allows spaces in comm.
  set -- ${stat##*) }
  [ "$#" -ge 20 ] && [ "$1" != Z ] || return 1
  guard_proc_start=${20}
}

guard_start_time() {
  read_guard_start_time "$1" && printf '%s\n' "$guard_proc_start"
}

start_guard() {
  local pid start count
  [ -x "$GUARD" ] || return 1
  set -- -t "${PMN_CHORD_MS:-2000}" -m "$STATE" -k "$KMS"
  [ "$(cat "$STATE/session.mode")" != freeze ] || set -- "$@" -M 131072
  [ "$(getprop persist.andr36oid.pmn.power)" != ignore ] || set -- "$@" -P
  : > "$STATE/audio.changed"
  "$GUARD" "$@" > "$STATE/guard.log" 2>&1 &
  pid=$!
  GUARD_PID=$pid
  read_guard_start_time "$pid" || return 1
  start=$guard_proc_start
  printf '%s %s\n' "$pid" "$start" > "$STATE/guard.pid"
  count=0
  until [ -f "$STATE/audio.ready" ]; do
    kill -0 "$pid" 2>/dev/null || return 1
    [ "$count" -lt 30 ] || return 1
    sleep 0.1; count=$((count+1))
  done
}

stop_guard() {
  local pid start count
  [ -s "$STATE/guard.pid" ] || return 0
  read -r pid start < "$STATE/guard.pid"
  case "$pid:$start" in *[!0-9:]*|:*|*:) return 1 ;; esac
  if read_guard_start_time "$pid" && [ "$guard_proc_start" = "$start" ]; then
    kill -TERM "$pid" 2>/dev/null
    count=0
    while read_guard_start_time "$pid" && [ "$guard_proc_start" = "$start" ]; do
      [ "$count" -lt 10 ] || { kill -KILL "$pid" 2>/dev/null; break; }
      sleep 0.05; count=$((count+1))
    done
  fi
  rm -f "$STATE/guard.pid"
}

resolve_port() {
  local spec
  spec=$1
  case "$spec" in
    PM|pm) echo PM ;;
    SELFTEST) echo SELFTEST ;;
    */*) spec=${spec##*/}; echo "${spec%.[sS][hH]}" ;;
    *) echo "${spec%.[sS][hH]}" ;;
  esac
}

panvk_files_present() {
  [ -s "$1/panfrost.json" ] && [ -s "$1/libvulkan_panfrost.so" ] &&
    [ -s "$1/libvulkan.so.1" ] && [ -s "$1/libSDL2-2.0.so.0" ]
}

refuse_panvk() {
  fail "$2"
  setprop sys.andr36oid.pmn.error "$1"
  rmdir "$STATE/lock"
  state idle
}

run_session() {
  local port mode rc games guard_rc assets freeze_until freeze_seconds policy
  local now idle next_battery interval prepared=0 audio_snapshot=
  discard_previous_boot
  port=$(resolve_port "$1")
  case "$port" in ''|.|..|*/*) fail "bad port name"; return 64 ;; esac
  if ! mkdir "$STATE/lock" 2>/dev/null; then
    if [ -f "$STATE/session.active" ]; then fail "a session is already running"; return 65; fi
    rmdir "$STATE/lock" 2>/dev/null; mkdir "$STATE/lock" || return 65
  fi
  cat /proc/sys/kernel/random/boot_id > "$STATE/session.boot_id" || { rmdir "$STATE/lock"; return 65; }
  if [ -d "$STATE/storage-reboot" ]; then
    : > "$STATE/storage-rearm"
  else
    : > "$LOG"; rm -f "$STATE/last-error"
  fi
  chmod 0644 "$LOG"
  rm -f "$STATE/abort" "$STATE/abort.tmp" "$STATE/exit.low-memory"
  rc=0
  timing session.begin
  state starting
  rm -f "$STATE/gpu-assets.source"
  if [ "${PMN_GPU:-}" = panvk ] && ! /system/bin/sh "$LIB/pmn-gpu.sh" check "$STATE"; then
    refuse_panvk panvk_device "PanVK GPU requirements are not met"
    return 68
  fi
  if ! games=$(games_source "$port"); then
    fail "${games:-games storage not found}"
    rmdir "$STATE/lock"; setprop sys.andr36oid.pmn.error start; state idle; return 66
  fi
  if [ "${PMN_GPU:-}" = panvk ]; then
    assets=$PANVK_ROOT
    if [ -n "$games" ] && ! panvk_files_present "$assets"; then
      assets=$games/subsystem/panvk
    fi
    if ! panvk_files_present "$assets"; then
      refuse_panvk panvk_files "PanVK runtime files are missing"
      return 68
    fi
  fi
  [ -n "$games" ] || { fail "games storage not found"; rmdir "$STATE/lock"; setprop sys.andr36oid.pmn.error start; state idle; return 66; }
  echo "$games" > "$STATE/games.source"
  if [ "$port" != PM ] && [ "$port" != SELFTEST ] && [ ! -f "$games/ports/$port.sh" ]; then
    fail "port script not found: $games/ports/$port.sh"; rmdir "$STATE/lock"; setprop sys.andr36oid.pmn.error start; state idle; return 66
  fi
  timing userland.begin
  mount_lower || { rmdir "$STATE/lock"; setprop sys.andr36oid.pmn.error start; state idle; return 67; }
  timing userland.end
  if [ "${PMN_GPU:-}" = panvk ]; then
    printf '%s\n' "$assets" > "$STATE/gpu-assets.source"
  fi

  levels_reset || { release_lower; rmdir "$STATE/lock" 2>/dev/null; setprop sys.andr36oid.pmn.error start; state idle; return 68; }
  rm -f "$STATE/session.mode" "$STATE/audio.ready" "$STATE/audio.changed" "$STATE/guard.pid"
  printf '%s\n' "$$" > "$STATE/session.active"
  trap 'restore; rmdir "$STATE/lock" 2>/dev/null; exit 130' INT TERM HUP
  arm_guardian

  if [ "${PMN_GPU:-}" != panvk ]; then
    # Kbase nodes already exist. PanVK needs to recreate them after handover.
    timing guest.prepare.begin
    run_guest "$port" prepare
    prepared=1
  fi
  if [ "$port" != SELFTEST ] || [ "${PMN_SELFTEST:-}" = audio ] || [ "${PMN_SELFTEST:-}" = vulkan ]; then
    timing prepare.levels-and-audio.begin
    (levels_snapshot_backlight && audio_prepare) &
    audio_snapshot=$!
    mode=$(pick_mode "$port" "$games" "$prepared")
  else
    mode=none
  fi
  [ "${PMN_GPU:-}" != panvk ] || mode=down
  log "session: port=$port mode=$mode"
  echo "$mode" > "$STATE/session.mode"

  if [ -n "$audio_snapshot" ] && ! wait "$audio_snapshot"; then
    fail "could not read Android display or audio state"
    rc=68
  fi
  if [ "$prepared" = 1 ] && [ ! -f "$STATE/guest.prepared" ] &&
     ! "$GUARD" --wait-stage "$STATE/guest.prepared" "$STATE/abort" 6000; then
    fail "guest preparation did not complete"
    rc=68
  fi
  if [ "$mode" != none ] && [ "$rc" = 0 ]; then
    { echo andr36oid-pmn > /sys/power/wake_lock; } 2>/dev/null || log "no kernel wake lock"
    if [ "$mode" = freeze ]; then
      if ! enter_freeze; then
        if [ -f "$STATE/session.frozen" ]; then
          rc=68
        else
          log "freeze: display setup unavailable before suspend, using down"
          mode=down
          echo down > "$STATE/session.mode"
          rm -f "$STATE/last-error"
          enter_down || rc=68
        fi
      fi
    else enter_down || rc=68
    fi
    if [ "$rc" = 0 ] && [ -s "$STATE/gpu-assets.source" ] && ! enter_panvk; then
      fail "PanVK GPU handover failed"; rc=68
    fi
    if [ "$rc" = 0 ] && ! levels_restore_backlight; then fail "could not seed port brightness"; rc=68; fi
    timing guard.begin
    if [ "$rc" = 0 ] && ! start_guard; then fail "could not start the audio and input guard"; rc=68; fi
    timing guard.end
  fi
  if [ "$rc" = 0 ]; then
    freeze_until=0
    interval=0.5
    if [ "$mode" = freeze ]; then
      interval=0.15
      freeze_seconds=$(getprop debug.andr36oid.pmn.freeze_seconds)
      # Longer characterization runs can opt in without extending regular sessions.
      case "$freeze_seconds" in ''|*[!0-9]*) freeze_seconds=0 ;; esac
      if [ "${#freeze_seconds}" -le 4 ] &&
         [ "$freeze_seconds" -ge 5 ] && [ "$freeze_seconds" -le 1900 ]; then
        freeze_until=$(($(cat "$STATE/frozen.since") + freeze_seconds))
      fi
    fi
    state running
    timing guest.start
    if [ "$prepared" = 1 ]; then
      : > "$STATE/guest.go"
    else
      run_guest "$port"
    fi
    read -r now idle < /proc/uptime
    next_battery=$((${now%%.*} + 30))
    while kill -0 "$GUEST_PID" 2>/dev/null; do
      if [ -s "$STATE/abort" ]; then log "exit requested: $(cat "$STATE/abort")"; break; fi
      read -r now idle < /proc/uptime
      now=${now%%.*}
      if [ "$freeze_until" -gt 0 ] && [ "$now" -ge "$freeze_until" ]; then
        log "freeze: experimental time limit reached"
        break
      fi
      if [ "$mode" != none ] && ! kill -0 "$GUARD_PID" 2>/dev/null; then
        wait "$GUARD_PID"; guard_rc=$?
        case "$guard_rc" in 10) log "exit requested: chord" ;; 11) log "exit requested: power" ;;
          13)
            log "exit requested: low memory during freeze"
            : > "$STATE/exit.low-memory"
            if policy=$(freeze_policy_file "$port" "$games") &&
               mkdir -p -m 0700 "$STATE/freeze-down"; then
              printf '%s\n' "$port" > "$policy"
            fi
            setprop sys.andr36oid.pmn.error low_memory
            ;;
          *) log "input or audio guard exited rc=$guard_rc" ;; esac
        break
      fi
      if [ "$now" -ge "$next_battery" ]; then
        battery_low && { log "battery almost empty, ending the session"; break; }
        next_battery=$((now + 30))
      fi
      sleep "$interval"
    done
    timing guest.exit-detected
    if kill -0 "$GUEST_PID" 2>/dev/null; then rc=143; else wait "$GUEST_PID"; rc=$?; fi
    log "port ended rc=$rc"
  fi
  restore || rc=69
  trap - INT TERM HUP
  rmdir "$STATE/lock" 2>/dev/null
  echo "$rc" > "$STATE/last-rc"; chmod 0644 "$STATE/last-rc"
  return "$rc"
}

bars_test() {
  local secs mode rc
  secs=${1:-5}
  [ -x "$KMS" ] || { echo "pmn-kms helper not installed" >&2; return 1; }
  mode=$(pick_mode)
  : > "$LOG"; echo "$mode" > "$STATE/session.mode"; printf '%s\n' "$$" > "$STATE/session.active"
  arm_guardian
  { echo andr36oid-pmn > /sys/power/wake_lock; } 2>/dev/null
  if [ "$mode" = freeze ] && [ "$secs" -gt 15 ]; then secs=15; fi
  if [ "$mode" = freeze ]; then enter_freeze; else enter_down; fi
  rc=$?
  [ "$rc" != 0 ] || { timeout $((secs + 5)) "$KMS" bars "$secs" >> "$LOG" 2>&1; rc=$?; }
  restore
  log "bars rc=$rc mode=$mode"
  return "$rc"
}

[ "$(id -u)" = 0 ] || { echo "andr36oid-pmn: must run as root" >&2; exit 1; }
cmd=${1:-}
case "$cmd" in
  __inner) inner "${2:-}" "${3:-}"; exit $? ;;
  run) [ -n "${2:-}" ] || { echo "usage: $0 run <port>" >&2; exit 2; }; run_session "$2"; exit $? ;;
  run-vulkan) [ -n "${2:-}" ] || exit 2; PMN_GPU=panvk; run_session "$2"; exit $? ;;
  launch-prop)
    port=$(getprop sys.andr36oid.pmn.port)
    PMN_GPU=$(getprop sys.andr36oid.pmn.gpu)
    setprop sys.andr36oid.pmn.gpu ""
    setprop sys.andr36oid.pmn.error ""
    setprop sys.andr36oid.pmn.request ""
    [ -n "$port" ] || exit 2
    run_session "$port"; exit $? ;;
  selftest)
    case "${2:-}" in
      '') PMN_SELFTEST=1 ;;
      audio) PMN_SELFTEST=audio ;;
      vulkan) PMN_SELFTEST=vulkan; PMN_GPU=panvk ;;
      *) exit 2 ;;
    esac
    export PMN_SELFTEST
    run_session SELFTEST; rc=$?; cat "$STATE/port.log"; exit "$rc" ;;
  bars) bars_test "${2:-5}"; exit $? ;;
  stop) timing stop.request; echo stop > "$STATE/abort"; sleep 3; restore; exit $? ;;
  restore) restore "${2:-}"; exit $? ;;
  restore-orphaned)
    discard_previous_boot
    owner=$(cat "$STATE/session.active" 2>/dev/null)
    case "$owner" in ''|*[!0-9]*) exit 0 ;; esac
    kill -0 "$owner" 2>/dev/null && exit 0
    restore "$owner"; exit $? ;;
  status)
    echo "state: $(cat "$STATE/state" 2>/dev/null)"; echo "mode: $(pick_mode)"
    echo "lend: $(getprop vendor.hwc.lend_master)"; echo "error: $(cat "$STATE/last-error" 2>/dev/null)"
    exit 0 ;;
  *) echo "usage: $0 run <port|PM> | run-vulkan <port> | launch-prop | stop | restore | selftest [audio|vulkan] | bars [s] | status" >&2; exit 2 ;;
esac
