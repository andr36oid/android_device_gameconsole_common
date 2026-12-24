#!/system/bin/sh
# Direct boot dependencies and owned-resource cleanup. Sourced by the broker.
DIRECT_HELPER=${A36_DIRECT_HELPER:-/system/bin/andr36oid-direct}
DIRECT_STATE="$CONTROL/direct"
DIRECT_CARD_BASE=${A36_DIRECT_CARD_BASE:-/mnt/andr36oid-direct}
direct_loading_state() {
  touch /dev/.andr36oid-loading-last && chown root:graphics /dev/.andr36oid-loading-last &&
    chmod 0660 /dev/.andr36oid-loading-last
}

direct_log() { log "direct: $*"; }
direct_stamp() {
  local uptime ignored
  IFS=' ' read -r uptime ignored < /proc/uptime || return 0
  printf '%s %s\n' "$uptime" "$1" >> "$STATE/direct-timing.log" || :
}
direct_open_android() {
  # Gate release never depends on persistent storage, cleanup or broker locks.
  publish boot_cover 0
  publish direct 0
  setprop sys.andr36oid.framework.allowed 1
  setprop sys.andr36oid.graphics.start 1
  direct_startup_write android || direct_log 'startup record unavailable after Android release'
  return 0
}
direct_dirty() {
  publish dirty 1
  publish dirty_reason "$1"
  setprop persist.andr36oid.subsystem.dirty 1
  direct_log "cleanup requires a later storage check: $1"
  mkdir -p "$DIRECT_STATE" && printf '%s\n' "$1" > "$DIRECT_STATE/dirty" &&
    printf '%s\n' "$(boot_id)" > "$DIRECT_STATE/dirty.boot" || :
  command -v attempt_call >/dev/null && attempt_call note cleanup_incomplete
  return 0
}

direct_card_path() {
  local record path block stamp
  [ -f "$DIRECT_STATE/card" ] && [ ! -L "$DIRECT_STATE/card" ] || return 1
  record=$(cat "$DIRECT_STATE/card") || return 1
  stamp=$(field "$record" boot); [ "$stamp" = "$(boot_id)" ] || return 1
  path=$(field "$record" path); block=$(field "$record" block)
  case "$path" in "$DIRECT_CARD_BASE/"[0-9A-F][0-9A-F][0-9A-F][0-9A-F]-[0-9A-F][0-9A-F][0-9A-F][0-9A-F]) ;; *) return 1 ;; esac
  case "$block" in /dev/block/mmcblk[0-9]*p[0-9]*) ;; *) return 1 ;; esac
  awk -v path="$path" -v block="$block" '$1==block && $2==path && $3=="exfat" {found=1} END {exit !found}' /proc/mounts || return 1
  printf '%s\n' "$path"
}
direct_image_cards() {
  local path
  path=$(direct_card_path) || return 0
  awk -v path="$path" '$2==path {print $2 "\t" substr($2,length($2)-8) "\t" $1 "\t" $4}' /proc/mounts
}
direct_mount_card() {
  local dev info uuid path existing
  [ "$(getprop sys.andr36oid.easyroms.ready)" = 1 ] || return 1
  dev=$(getprop sys.andr36oid.easyroms.dev)
  DIRECT_GAMES_DEV=$dev
  if [ -z "$dev" ]; then [ -d /data/media/0 ]; return $?; fi
  case "$dev" in mmcblk[0-9]*p[0-9]*) ;; *) return 1 ;; esac
  dev="/dev/block/$dev"
  [ -b "$dev" ] || return 1
  existing=$(awk -v block="$dev" '$1==block || $1=="/dev/block/vold/'"$(getprop sys.andr36oid.easyroms.id)"'" {print $2}' /proc/mounts)
  [ -z "$existing" ] || return 1
  info=$("$SUPPORT" direct-volume "$dev") || return 1
  uuid=$(field "$info" uuid)
  case "$uuid" in [0-9A-F][0-9A-F][0-9A-F][0-9A-F]-[0-9A-F][0-9A-F][0-9A-F][0-9A-F]) ;; *) return 1 ;; esac
  path="$DIRECT_CARD_BASE/$uuid"
  mkdir -p "$DIRECT_STATE" "$path" && chmod 0700 "$DIRECT_STATE" || return 1
  [ "$(readlink -f "$path")" = "$path" ] && ! mounted_at "$path" || return 1
  # Journal before the mount; recovery can finish either side of interruption.
  printf 'format=1\nboot=%s\npath=%s\nblock=%s\n' "$(boot_id)" "$path" "$dev" > "$DIRECT_STATE/card.tmp" &&
    mv -f "$DIRECT_STATE/card.tmp" "$DIRECT_STATE/card" || return 1
  mount -t exfat -o rw,nosuid,nodev,noexec,noatime,uid=0,gid=1023,fmask=0007,dmask=0007 "$dev" "$path" || return 1
  direct_card_path >/dev/null
}
direct_release_card() {
  local path
  if path=$(direct_card_path); then
    if ! "$GUEST" --bounded-exec 2 -- /system/bin/umount "$path"; then
      direct_dirty games_volume_busy
      "$GUEST" --bounded-exec 2 -- /system/bin/umount -l "$path" || return 1
    fi
    rmdir "$path" 2>/dev/null || :
  elif [ -e "$DIRECT_STATE/card" ]; then
    # Reboot discards mounts but preserves this journal. Retire an old record
    # only after proving its exact owned path has no mount in this boot.
    local record
    record=$(cat "$DIRECT_STATE/card") || return 1
    path=$(field "$record" path)
    case "$path" in "$DIRECT_CARD_BASE/"[0-9A-F][0-9A-F][0-9A-F][0-9A-F]-[0-9A-F][0-9A-F][0-9A-F][0-9A-F]) ;; *) return 1 ;; esac
    ! mounted_at "$path" || return 1
  fi
  rm -f "$DIRECT_STATE/card"
}
direct_late_fallback() {
  local reason
  reason=$1
  direct_log "late startup required: $reason"
  if [ "$(getprop persist.andr36oid.subsystem.boot_menu)" = 1 ]; then
    case "$(prop boot_menu_state)" in ''|preparing) boot_menu_status skipped "$reason";; esac
  fi
  publish direct_reason "$reason"
  direct_open_android
  direct_release_card || direct_dirty games_volume_release
  return 0
}
direct_recover_previous_boot() {
  local previous current dirty dirty_boot
  [ -d "$STATE/session.lock" ] || return 0
  [ ! -L "$STATE/session.lock" ] && [ ! -L "$STATE/session.lock/boot_id" ] || return 1
  previous=$(cat "$STATE/session.lock/boot_id" 2>/dev/null) || return 1
  current=$(boot_id)
  # Missing/current-boot ownership is not evidence of a dead session. Never
  # kill a PID, unmount a path or detach a loop from this boot's journal here.
  [ -n "$previous" ] && [ -n "$current" ] && [ "$previous" != "$current" ] || return 1
  acquire_operation recover || return 1
  # Recheck ownership under the locks in case another broker replaced it.
  if [ "$(cat "$STATE/session.lock/boot_id" 2>/dev/null)" != "$previous" ] ||
     { [ -e "$DIRECT_STATE/card" ] &&
       [ "$(field "$(cat "$DIRECT_STATE/card" 2>/dev/null)" boot)" != "$previous" ]; }; then
    release_operation; return 1
  fi
  dirty=$(getprop persist.andr36oid.subsystem.dirty)
  dirty_boot=$(cat "$DIRECT_STATE/dirty.boot" 2>/dev/null) || dirty_boot=
  if [ "$dirty" = 1 ] && [ -n "$dirty_boot" ] && [ "$dirty_boot" != "$previous" ]; then
    release_operation; return 1
  fi
  if ! recover_session_locked || ! direct_release_card; then release_operation; return 1; fi
  # The old boot's mounts/loops have disappeared. Keep a diagnostic/check
  # marker, rather than carrying its live-session admission veto forever.
  mkdir -p "$DIRECT_STATE" && printf 'boot=%s\ndirty=%s\n' "$previous" "$dirty" > "$DIRECT_STATE/recovered-previous-boot" || {
    release_operation; return 1;
  }
  if [ "$dirty" = 1 ]; then
    rm -f "$DIRECT_STATE/dirty" "$DIRECT_STATE/dirty.boot" || { release_operation; return 1; }
    publish dirty 0; publish dirty_reason ""
    setprop persist.andr36oid.subsystem.dirty 0 || { release_operation; return 1; }
  fi
  release_operation
  direct_log "retired previous-boot session journal ($previous)"
}

# Only SD devices other than the actual games disk require vold. Android
# can use either slot for userdata. Ignore soldered eMMC and USB here.
mount_second_sd() {
  local disk type games=$1 data
  # A .noroms installation has no EASYROMS device. Exclude the userdata
  # disk just as easyroms.sh does, even when it lacks partition seven.
  if [ -z "$games" ]; then
    case "$(getprop ro.boot.fstab_suffix)" in
      ""|rk30board) data=/dev/block/platform/ff370000.dwmmc/by-name/userdata ;;
      emmcsd) data=/dev/block/by-name/a36data ;;
      *) data= ;;
    esac
    if [ -n "$data" ] && data=$(readlink -f "$data"); then
      games=${data##*/}
    fi
  fi
  for disk in /sys/block/mmcblk*; do
    [ "${disk##*/}" != "${games%p*}" ] && [ -r "$disk/device/type" ] || continue
    IFS= read -r type < "$disk/device/type" || continue
    [ "$type" = SD ] && return 0
  done
  return 1
}
mount_needs_android() {
  local path=
  mount_second_sd "${DIRECT_GAMES_DEV:-}" && return 0
  [ -e "$CONTROL/mounts-v1.json" ] || return 1
  [ -z "${DIRECT_GAMES_DEV:-}" ] || path=$(direct_card_path) || return 0
  ! "$DIRECT_HELPER" mounts early "" "" "$path"
}
direct_prepare() {
  # This init exec performs bounded admission only. The existing disabled init
  # service runs the session after the action queue resumes.
  local saved held chosen descriptor check
  : > "$STATE/direct-timing.log"
  direct_stamp admission_enter
  local graphics_owner=${A36_EARLY_OWNER:-/dev/.andr36oid-graphics-owner}
  if [ -L "$graphics_owner" ] && [ "$(readlink "$graphics_owner")" = android ]; then
    # The early Android decision is final for this boot. In particular a
    # direct-prepare retry must not paint the Linux splash over SurfaceFlinger.
    if mkdir -p "$BOOT_GUARD" && mkdir "$BOOT_GUARD/early-android-recorded" 2>/dev/null; then
      boot_menu_status disabled
      publish boot_override 0
      boot_choose_android 0
      publish boot_deciding 0
    fi
    direct_open_android
    return 0
  fi
  if [ "$(prop direct_exec_failed)" = 1 ]; then
    direct_late_fallback previous_cleanup; return 0
  fi
  if ! direct_recover_previous_boot; then
    direct_late_fallback previous_cleanup; return 0
  fi
  if [ "$(getprop persist.andr36oid.subsystem.dirty)" = 1 ]; then
    direct_late_fallback previous_cleanup; return 0
  fi
  boot_menu_prepare
  saved=$(getprop persist.andr36oid.subsystem.default)
  if boot_menu_choice; then
    if [ "$BOOT_MENU_TARGET" = android ]; then saved=android; else saved=subsystem; fi
  fi
  held=$(boot_start_snapshot)
  if { [ "$saved" = subsystem ] && [ "$held" = 0 ]; } ||
     { [ "$saved" != subsystem ] && [ "$held" = 1 ]; }; then :
  else
    direct_log "intentional Android START=$held"
    if mkdir "$BOOT_GUARD" 2>/dev/null; then
      publish boot_override "$held"
      boot_choose_android "$held"
      publish boot_deciding 0
    fi
    direct_open_android
    return 0
  fi
  chosen=$(getprop "$BOOT_CONTAINER_PROP")
  [ "$saved" = subsystem ] || chosen=
  if boot_menu_choice && [ "$BOOT_MENU_TARGET" != android ]; then chosen=$BOOT_MENU_TARGET; fi
  [ -n "$chosen" ] || chosen=$(getprop "$SELECT_PROP")
  descriptor=$(container_descriptor "$chosen") || descriptor=
  command -v attempt_boot_begin >/dev/null && attempt_boot_begin "$held" "$chosen"
  publish boot_label "$(boot_container_label "$descriptor")"
  # Root and the existing graphics-uid bootanimation share this non-secret
  # volatile shuffle bag. Both renderers must get the approved sheets.
  direct_loading_state || { direct_late_fallback loading_state; return $?; }
  publish boot_cover 1
  setprop sys.andr36oid.framework.allowed 0
  publish direct_reason checking
  case "$(getprop ro.bootmode)" in ''|unknown|normal) ;; *) direct_late_fallback boot_mode; return $? ;; esac
  [ -z "$(getprop sys.powerctl)" ] || { direct_late_fallback shutdown; return $?; }
  [ "$(getprop sys.andr36oid.hotfix.applying)" != 1 ] || { direct_late_fallback hotfix; return $?; }
  direct_stamp policy_begin
  check=$("$DIRECT_HELPER" policy 2>&1) || { direct_late_fallback "$check"; return $?; }
  "$DIRECT_HELPER" certified >/dev/null 2>&1 || { direct_late_fallback setup_certificate; return $?; }
  direct_stamp policy_ready
  if ! "$GUEST" --check-active-display; then
    direct_late_fallback display_not_ready; return $?
  fi
  # Paint the named loading sheet before storage work. Subsequent admission and
  # handoff keep this same picture until the guest takes DRM.
  FAMILY=$chosen
  direct_stamp loading_begin
  show_splash || { direct_late_fallback loading_picture; return $?; }
  publish direct_cover_drawn 1
  direct_stamp loading_ready
  if [ -e "$CONTROL/release-lifecycle/intent" ] || [ -e "$CONTROL/release/journal" ] ||
     [ -e "$CONTROL/partition-update/journal" ] || [ -e /cache/recovery/command ]; then
    direct_late_fallback maintenance_pending; return $?
  fi
  direct_startup_write preparing "$chosen" || { direct_late_fallback startup_record; return $?; }
  setprop ctl.start andr36oid-subsystem-boot-watch
  attempt_call step 1 end ok
  attempt_call step 2 begin starting
  acquire_operation direct || { direct_late_fallback storage_busy; return $?; }
  direct_stamp storage_lock_ready
  if ! direct_mount_card; then release_operation; direct_late_fallback games_storage; return $?; fi
  if mount_needs_android; then
    # Return the direct-owned card before opening the Android gate. The
    # bounded cleanup in the normal fallback will retry an incomplete job.
    direct_release_card || direct_dirty games_volume_release
    release_operation; direct_late_fallback android_storage; return $?
  fi
  direct_stamp games_card_ready
  chosen=$(getprop "$BOOT_CONTAINER_PROP")
  [ "$saved" = subsystem ] || chosen=
  if boot_menu_choice && [ "$BOOT_MENU_TARGET" != android ]; then chosen=$BOOT_MENU_TARGET; fi
  if [ -z "$chosen" ]; then chosen=$(getprop "$SELECT_PROP"); fi
  if ! resolve_selected_image "$chosen"; then release_operation; direct_late_fallback chosen_root; return $?; fi
  direct_stamp selected_root_ready
  descriptor=$(container_descriptor "$FAMILY") || descriptor=
  if [ "$(field "$descriptor" generation)" != "$GENERATION" ] ||
     [ "$(field "$descriptor" kind)" != fullscreen ] ||
     [ ! -f "$CONTROL/ready/$(ready_key)" ] || ! container_content_ready "$FAMILY" "$GENERATION"; then
    release_operation; direct_late_fallback root_not_prepared; return $?
  fi
  attempt_call step 2 end ok
  direct_stamp private_files_ready
  publish direct 1; publish direct_reason admitted
  direct_startup_write admitted "$FAMILY" || { release_operation; direct_late_fallback startup_record; return $?; }
  direct_log "admitted container=$FAMILY"
  A36_DIRECT_BOOT=1 A36_BOOT_PRE_RESOLVED=1 A36_BOOT_DEFER_DISPATCH=1 A36_BOOT_RESOLVE_SECONDS=0 boot_decision
  direct_stamp decision_ready
  release_operation
  if [ "$(getprop sys.andr36oid.boottarget)" = subsystem ]; then
    # Not "request": init may see that one late, and would start once more after the session.
    publish run_wanted 1
    setprop ctl.start andr36oid-subsystem
    direct_stamp session_dispatched
  else
    direct_open_android; direct_release_card || direct_dirty games_volume_release
  fi
}
direct_begin_session() {
  [ "${A36_DIRECT_BOOT:-0}" = 1 ] || return 0
  if pidof system_server >/dev/null || [ "$(getprop init.svc.surfaceflinger)" = running ]; then
    direct_log 'framework/display gate was not held'; return 1
  fi
  printf 'andr36oid-subsystem\n' > "${A36_POWER_DIR:-/sys/power}/wake_lock" || return 1
  : > "$STATE/session.handoff" || return 1
  DID_HANDOFF=1; ATTEMPT_HANDED_OFF=1
  cpu_transition_begin entry
  direct_log 'native session owns startup; Android framework has not started'
  start_direct_network
}
start_direct_network() {
  [ "${A36_DIRECT_BOOT:-0}" = 1 ] || return 0
  mkdir -p "$DIRECT_STATE" || return 1
  : > "$DIRECT_STATE/resolv.conf" && chmod 0644 "$DIRECT_STATE/resolv.conf" || return 1
  ( trap - EXIT HUP INT TERM; export A36_ATTEMPT_ID="$ATTEMPT_ID" A36_STATE="$STATE"; exec 3>&- 4>&- 5>&- 6>&- 7>&- 9>&-; exec "$DIRECT_HELPER" wifi-run ) \
    </dev/null >> "$DIRECT_STATE/network.log" 2>&1 &
  record_session_worker direct-network "$!"
  direct_log 'Wi-Fi worker dispatched; picture does not wait for networking'
}
stop_direct_network() {
  local pid stamp boot extra
  if [ -f "$STATE/session.direct-network" ]; then
    read -r pid stamp boot extra < "$STATE/session.direct-network" || return 1
    [ -z "$extra" ] || return 1
    # The DHCP client is inside this worker. TERM closes its packet socket,
    # removes its lease, detaches the native interface and stops supplicant.
    "$DIRECT_HELPER" stop-network "$pid" "$stamp" "$boot" || return 1
    wait "$pid" 2>/dev/null || :
    rm -f "$STATE/session.direct-network" "$STATE/session.direct-network.tmp"
  fi
  if [ "${A36_DIRECT_BOOT:-0}" = 1 ]; then
    # Also covers a dead worker whose deferred cleanup did not run. Do not
    # start Android until init has reaped the native supplicant instance.
    setprop ctl.stop wpa_supplicant || return 1
    wait_service_stopped wpa_supplicant || return 1
    publish direct_network stopped
  fi
}

direct_startup_write() {
  mkdir -p "$DIRECT_STATE" || return 1
  printf 'format=1\nboot=%s\nmode=%s\ncontroller_pid=%s\ncontroller_start=%s\nsource_id=%s\n' \
    "$(boot_id)" "$1" "$$" "$(process_start $$)" "${2:-}" > "$DIRECT_STATE/startup.tmp" &&
    chmod 0600 "$DIRECT_STATE/startup.tmp" && mv -f "$DIRECT_STATE/startup.tmp" "$DIRECT_STATE/startup"
}
direct_startup_guard() {
  local record
  [ -f "$DIRECT_STATE/startup" ] || return 0
  record=$(cat "$DIRECT_STATE/startup") || return 1
  [ "$(field "$record" boot)" = "$(boot_id)" ] || return 0
  "$DIRECT_HELPER" startup-guard "$DIRECT_STATE" "$STATE"
}
direct_failopen() {
  local A36_DIRECT_BOOT=1 record id
  # A stuck controller/lock/record must not strand a console without serial.
  direct_open_android
  setprop ctl.stop andr36oid-subsystem
  direct_dirty direct_recovery
  publish boot_pending 0; publish boot_token ""; publish boot_cover 0
  publish boot_reason failed_launch
  setprop "$BOOT_ERROR_PROP" failed_launch
  setprop "$BOOT_DETAIL_PROP" direct_preparation_failed
  if command -v attempt_boot_begin >/dev/null; then
    attempt_boot_begin "$(prop boot_override)" "$(getprop "$SELECT_PROP")"
    attempt_call fail direct_preparation_failed
    attempt_call end failed android fallback
  fi
  # Record best effort, after opening Android. Never wait for the result lock.
  if boot_result_lock; then boot_outcome failed failed_launch; boot_result_unlock; fi
  if acquire_operation recover; then
    if [ -d "$STATE/session.lock" ]; then recover_session_locked || :; fi
    direct_release_card || direct_dirty games_volume_release
    release_operation
  fi
  return 0
}
