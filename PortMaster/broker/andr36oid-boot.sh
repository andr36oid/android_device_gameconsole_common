#!/system/bin/sh
# Ordinary Android boot first, then the proven framework-down handoff.
BOOT_GUARD=${A36_BOOT_GUARD:-/dev/.andr36oid-subsystem-boot}
BOOT_FAIL_PROP=persist.andr36oid.subsystem.autostart_failures
BOOT_MANUAL_FAIL_PROP=persist.andr36oid.subsystem.manual_failures
BOOT_MANUAL_ID_PROP=persist.andr36oid.subsystem.manual_identity
boot_counter_select() {
  BOOT_ATTEMPT_FAIL_PROP=$BOOT_FAIL_PROP
  BOOT_ATTEMPT_ID_PROP=$BOOT_IDENTITY_PROP
  if [ "$(prop boot_override)" = 1 ] || [ "$(prop boot_manual)" = 1 ]; then
    BOOT_ATTEMPT_FAIL_PROP=$BOOT_MANUAL_FAIL_PROP; BOOT_ATTEMPT_ID_PROP=$BOOT_MANUAL_ID_PROP
  fi
}
BOOT_ERROR_PROP=persist.andr36oid.subsystem.autostart_error
BOOT_CONTAINER_PROP=persist.andr36oid.subsystem.boot_container
BOOT_IDENTITY_PROP=persist.andr36oid.subsystem.autostart_identity
BOOT_DETAIL_PROP=persist.andr36oid.subsystem.autostart_detail
boot_result_lock() {
  exec 5>"$BOOT_GUARD/result.lock"
  flock -n 5 5>&5 || { exec 5>&-; return 1; }
}
boot_result_unlock() {
  # mksh can retain an exec-redirection backup while unwinding nested
  # functions. Unlock the open file description explicitly before closing it.
  flock -u 5 5>&5 || :
  exec 5>&-
}
boot_container_label() {
  local name version helper label
  helper=${DIRECT_HELPER:-${A36_DIRECT_HELPER:-/system/bin/andr36oid-direct}}
  if [ -x "$helper" ]; then
    if label=$(printf '%s\n' "$1" | "$helper" descriptor-label); then printf '%s\n' "$label"; return 0; fi
  fi
  case "$(field "$1" system)" in
    darkos) name=dArkOS ;; darkosre) name=dArkOSRE ;; darkosen) name=dArkOSen ;; davos) name=DavOS ;;
    arkos) name=ArkOS ;; arkos4clone) name=ArkOS4Clone ;; darkos4clone) name=dArkOS4Clone ;;
    mustardos) name=MustardOS ;;
    openwrt) name=OpenWrt ;; debian) name=Debian ;; *) name='the chosen container' ;;
  esac
  version=$(field "$1" version)
  printf '%s%s\n' "$name" "${version:+ $version}"
}
boot_outcome() {
  publish boot_outcome_token "$(boot_id)"
  publish boot_outcome "$1"
  log "boot outcome: $1 reason=${2:-} counter=$(getprop "$BOOT_FAIL_PROP")"
}
boot_choose_android() {
  # Cancel before scanning/storage waits. A delayed watcher must lose its token
  # before any app broadcast can interpret an old pending/error as a failure.
  boot_result_lock || return 1
  publish boot_android 1
  publish boot_cover 0
  publish boot_token ""; publish boot_pending 0
  publish boot_source ""; publish boot_identity ""; publish boot_detail ""
  setprop "$BOOT_ERROR_PROP" ""; setprop "$BOOT_DETAIL_PROP" ""
  publish boot_reason android
  boot_outcome android "$1"
  setprop sys.andr36oid.boottarget android
  boot_result_unlock
  boot_notify_state
}
boot_phase_write() {
  local token=$1 phase=$2 stamp
  stamp=$(process_start $$) || return 1
  printf 'token=%s\nphase=%s\npid=%s\nstart=%s\n' "$token" "$phase" "$$" "$stamp" > "$BOOT_GUARD/phase.tmp" &&
    chmod 0600 "$BOOT_GUARD/phase.tmp" && mv -f "$BOOT_GUARD/phase.tmp" "$BOOT_GUARD/phase"
}
boot_scan_refresh() {
  local tries=0
  # One init service owns automatic boot/return scans. Explicit scan calls still
  # take the normal locks. A return trigger may precede the old broker's exit.
  while ! scan_images; do
    # A running guest needs no automatic scan. An ended/returning broker
    # can still own its locks: retry until that teardown releases them.
    if session_active && [ "$(prop session)" = running ]; then return 0; fi
    tries=$((tries+1)); [ "$tries" -lt 30 ] || return 1
    sleep 1
  done
}
boot_wait_storage() {
  [ "${A36_DIRECT_BOOT:-0}" != 1 ] || return 0
  local info selected tries=0 id
  selected=${1-$(getprop "$SELECT_PROP")}
  # Even a prepared LINUX partition cannot supply an Android-only mapping.
  # No extra delay for the original single-card, default boot.
  local need=normal
  if mount_second_sd "$(getprop sys.andr36oid.easyroms.dev)"; then need=sd2; fi
  if [ "$need" = sd2 ] || [ -e "$CONTROL/mounts-v1.json" ]; then
    while [ "$tries" -lt 30 ]; do
      if [ "$(getprop sys.andr36oid.easyroms.ready)" = 1 ] &&
         "$DIRECT_HELPER" mounts ready "$need" "$tries" 2>/dev/null; then break; fi
      sleep 1; tries=$((tries+1))
    done
  fi
  # LINUX on the boot card is independent of vold mounting a games card.
  # Geometry alone does not prove that the reserved partition holds a system.
  if command -v prepared_probe >/dev/null && prepared_probe cached &&
     { [ -z "$selected" ] || [ "$selected" = "$(field "$PREPARED_INFO" source_id)" ]; }; then return 0; fi
  # ready=1 with no id is the resolver's explicit no-games-card result. Before
  # ready, an empty id is NOT proof that vold has no card to mount.
  while [ "$(getprop sys.andr36oid.easyroms.ready)" != 1 ] && [ "$tries" -lt 30 ]; do
    sleep 1; tries=$((tries+1))
  done
  id=$(getprop sys.andr36oid.easyroms.id)
  [ -z "$id" ] || wait_games_card_mount "$((30-tries))" || :
}
boot_notify_state() {
  if command -v update_settings_entry >/dev/null; then update_settings_entry org.andr36oid.subsystemsetup; fi
}
boot_start_snapshot() {
  local file record held stamp
  [ "$(getprop persist.andr36oid.subsystem.boot_menu)" != 1 ] || { echo 0; return 0; }
  file=${A36_BOOT_KEY_STATE:-/dev/.andr36oid-subsystem-start}
  if [ -f "$file" ] && [ ! -L "$file" ] && [ "$(stat -c %s "$file")" -le 256 ]; then
    record=$(cat "$file") || record=
    if [ "$(field "$record" format)" = 1 ] && [ "$(field "$record" boot)" = "$(boot_id)" ]; then
      held=$(field "$record" held); stamp=$(field "$record" uptime)
      case "$held" in 0|1) log "boot START snapshot: held=$held sampled_uptime=$stamp"; printf '%s\n' "$held"; return 0 ;; esac
    fi
  fi
  log 'early START snapshot unavailable; keeping the saved boot choice'
  echo 0
}
boot_fallback() {
  local reason previous
  reason=$1; previous=$2
  publish boot_cover 0
  if command -v attempt_call >/dev/null; then
    case "$reason" in busy) attempt_call fail storage_busy;; no_image) attempt_call fail storage_missing;; *) attempt_call fail system_start_failed;; esac
    attempt_call end failed android fallback
  fi
  A36_ONCE_ID=$previous
  publish boot_reason "$reason"; publish boot_deciding 0; publish boot_pending 0
  setprop sys.andr36oid.boottarget android
  setprop "$BOOT_ERROR_PROP" "$reason"
  boot_outcome failed "$reason"
  # Restore the normal default publication for Android's home/launcher. A missing
  # pinned boot container must not hide an available ordinary default.
  if [ "${A36_DIRECT_BOOT:-0}" != 1 ]; then boot_scan_refresh || :; fi
  log "boot fallback: $reason; saved choice retained"
  boot_notify_state
}
boot_decision() {
  if [ "$(prop direct_exec_failed)" = 1 ]; then
    # Android is already released by the native parent. Reconcile structured
    # history only after that release, never retry the same failed admission.
    local failed_cause failed_source
    failed_cause=$(prop direct_failure)
    case "$failed_cause" in direct_preparation_failed|direct_admission_timeout) :;; *) failed_cause=direct_admission_timeout;;esac
    mkdir -p "$BOOT_GUARD" || :
    # A later app scan or boot broadcast must not create another attempt for
    # this same failed admission. Android is already open if recording fails.
    if ! mkdir "$BOOT_GUARD/exec-failure-recorded" 2>/dev/null; then return 0; fi
    failed_source=$(prop boot_source)
    [ -n "$failed_source" ] || failed_source=$(getprop "$BOOT_CONTAINER_PROP")
    [ -n "$failed_source" ] || failed_source=$(getprop "$SELECT_PROP")
    if command -v attempt_boot_begin >/dev/null; then
      attempt_boot_begin "$(prop boot_override)" "$failed_source"
      attempt_call fail "$failed_cause"
      attempt_call end failed android fallback
    fi
    publish boot_cover 0; publish boot_reason failed_launch
    setprop "$BOOT_ERROR_PROP" failed_launch
    setprop "$BOOT_DETAIL_PROP" "$failed_cause"
    boot_outcome failed failed_launch
    return 0
  fi
  if ! mkdir "$BOOT_GUARD" 2>/dev/null; then boot_scan_refresh || :; return 0; fi
  if session_active || [ "$(getprop init.svc.andr36oid-subsystem)" = running ]; then boot_scan_refresh || :; return 0; fi
  local effective saved target held=0 failures token chosen previous deadline identity kind resolved descriptor last=busy
  saved=$(getprop persist.andr36oid.subsystem.default)
  effective=$saved; [ "$effective" = subsystem ] || effective=android
  chosen=$(getprop "$BOOT_CONTAINER_PROP")
  previous=${A36_ONCE_ID:-}
  target=$(getprop persist.andr36oid.subsystem.default_target); [ "$target" = PM ] || target=ES
  # The key was sampled already by post-fs-data. Never read input here: a later
  # storage wait or slow Android boot must not require keeping START pressed.
  held=$(boot_start_snapshot)
  if [ "$held" = 1 ]; then
    if [ "$effective" = android ]; then effective=subsystem; chosen=; else effective=android; fi
  fi
  if boot_menu_choice; then
    if [ "$BOOT_MENU_TARGET" = android ]; then effective=android; else effective=subsystem; chosen=$BOOT_MENU_TARGET; fi
  fi
  log "boot selection: START=$held effective=$effective target=$target container=${chosen:-default}"
  publish_pairs "$PROP.boot_override" "$held" "$PROP.boot_manual" "${BOOT_MENU_MANUAL:-0}" "$PROP.boot_deciding" 1 || { boot_fallback state_failed "$previous"; return 0; }
  boot_outcome deciding
  if [ "$effective" != subsystem ]; then
    boot_choose_android "$held"
    boot_scan_refresh || :
    publish boot_reason android; publish boot_deciding 0
    return 0
  fi
  if [ -n "$chosen" ] && ! valid_id "$chosen"; then boot_fallback invalid_choice "$previous"; return 0; fi
  if [ "${A36_BOOT_PRE_RESOLVED:-0}" != 1 ]; then
    command -v attempt_boot_begin >/dev/null && attempt_boot_begin "$held" "$chosen"
    command -v attempt_call >/dev/null && attempt_call step 1 end ok
    command -v attempt_call >/dev/null && attempt_call step 2 begin starting
  fi
  A36_ONCE_ID=$chosen
  boot_wait_storage "${chosen:-$(getprop "$SELECT_PROP")}"
  deadline=$(( $(clock_seconds) + ${A36_BOOT_RESOLVE_SECONDS:-60} ))
  while :; do
    if session_active || [ "$(getprop init.svc.andr36oid-subsystem)" = running ]; then
      A36_ONCE_ID=$previous; publish boot_reason session_active; publish boot_deciding 0; return 0
    fi
    if [ "$held" = 0 ] && [ "${BOOT_MENU_MANUAL:-0}" = 0 ] && [ "$(getprop persist.andr36oid.subsystem.default)" != subsystem ]; then
      A36_ONCE_ID=$previous; publish boot_reason android; publish boot_deciding 0; return 0
    fi
    if A36_BOOT_RESOLVE_ONLY=1 scan_images; then
      [ "$(prop image)" != 1 ] || break
      last=no_image
    else last=busy; fi
    if [ "$(clock_seconds)" -ge "$deadline" ]; then boot_fallback "$last" "$previous"; return 0; fi
    publish boot_reason waiting_storage
    sleep 1
  done
  resolved=$(prop resolved)
  valid_id "$resolved" && valid_id "${GENERATION:-}" || { boot_fallback no_image "$previous"; return 0; }
  descriptor=$(container_descriptor "$resolved") || descriptor=
  publish boot_label "$(boot_container_label "$descriptor")"
  kind=$(field "$descriptor" kind)
  publish boot_source "$resolved"
  if [ "$kind" != fullscreen ]; then boot_fallback not_fullscreen "$previous"; return 0; fi
  # The Debian desktop opens from Android only; its power-on boot is not built yet.
  [ "$(field "$descriptor" system)" != debian ] || { boot_fallback not_fullscreen "$previous"; return 0; }
  if [ "$target" = PM ] && [ "$(field "$descriptor" portmaster)" != 1 ]; then
    target=ES
    log 'boot selection: this container has no PortMaster; opening EmulationStation'
  fi
  identity=$(printf '%s:%s' "$resolved" "$GENERATION" | sha256sum | cut -d' ' -f1)
  boot_counter_select
  failures=$(getprop "$BOOT_ATTEMPT_FAIL_PROP")
  case "$failures" in ''|0) failures=0;; 1) failures=1;; *) failures=2;; esac
  # Old counters had no source identity. Re-scope once; an unrelated or updated
  # container must not inherit another root's failures forever.
  if [ "$(getprop "$BOOT_ATTEMPT_ID_PROP")" != "$identity" ]; then failures=0; fi
  if [ "$failures" = 2 ]; then boot_fallback fail_safe "$previous"; return 0; fi
  [ "$failures" -lt 2 ] || failures=1
  token=$(boot_id)
  # Physical choices have their own scoped history; a stuck START cannot loop.
  if ! setprop "$BOOT_ATTEMPT_ID_PROP" "$identity" || ! setprop "$BOOT_ATTEMPT_FAIL_PROP" "$((failures+1))" || ! boot_phase_write "$token" waiting; then
    boot_fallback state_failed "$previous"; return 0
  fi
  publish_pairs "$BOOT_ERROR_PROP" "" "$BOOT_DETAIL_PROP" "" "$PROP.boot_detail" "" || { boot_fallback state_failed "$previous"; return 0; }
  boot_outcome pending
  # Publish the complete launch identity before the pending commit. A reader
  # must never adopt a token while its source/target still describes last boot.
  publish_pairs "$PROP.boot_token" "$token" "$PROP.boot_reason" launching \
    "$PROP.boot_source" "$resolved" "$PROP.boot_identity" "$identity" \
    "$PROP.once_id" "$resolved" "$PROP.rootfs" "" "$PROP.handoff" 1 "$PROP.port" "$target" || { boot_fallback state_failed "$previous"; return 0; }
  publish boot_pending 1 || { boot_fallback state_failed "$previous"; return 0; }
  setprop sys.andr36oid.boottarget subsystem
  setprop ctl.start andr36oid-subsystem-boot-watch
  A36_ONCE_ID=$previous
  publish boot_deciding 0
  if [ "${A36_BOOT_DEFER_DISPATCH:-0}" != 1 ]; then
    publish request run
    if [ "${A36_DIRECT_BOOT:-0}" = 1 ]; then setprop ctl.start andr36oid-subsystem; fi
  fi
}
boot_autostart_capture() {
  AUTO_BOOT_TOKEN=
  if [ "$(prop boot_pending)" = 1 ] && [ "$(prop boot_token)" = "$(boot_id)" ]; then
    AUTO_BOOT_TOKEN=$(prop boot_token)
    # Covers lock/admission exits before the ordinary session EXIT trap exists.
    trap 'boot_autostart_end "$?"' EXIT
  fi
}
boot_autostart_running() {
  if [ -z "${AUTO_BOOT_TOKEN:-}" ]; then
    # A successful app retry also clears the previous warning. Retain the
    # historical failed boot outcome and its scoped failure count.
    if [ "${FRONTEND_CONFIRMED:-0}" = 1 ] && [ -n "$(getprop "$BOOT_ERROR_PROP")" ]; then
      setprop "$BOOT_ERROR_PROP" ""; setprop "$BOOT_DETAIL_PROP" ""
      BOOT_WARNING_CLEARED=1
    fi
    return 0
  fi
  [ "${FRONTEND_CONFIRMED:-0}" = 1 ] && [ "$(prop boot_source)" = "$FAMILY" ] || return 1
  boot_result_lock || return 1
  if [ "$(prop boot_token)" != "$AUTO_BOOT_TOKEN" ] || [ "$(prop boot_android)" = 1 ]; then boot_result_unlock; return 1; fi
  if ! boot_phase_write "$AUTO_BOOT_TOKEN" running; then boot_result_unlock; return 1; fi
  publish boot_pending 0; publish boot_reason running
  boot_outcome running
  boot_result_unlock
}
boot_autostart_end() {
  [ -n "${AUTO_BOOT_TOKEN:-}" ] || return 0
  local rc reason detail
  rc=${1:-1}
  if [ "${SESSION_USER_EXIT:-0}" = 1 ] ||
     { [ "$rc" = 0 ] && [ "${FRONTEND_CONFIRMED:-0}" = 1 ]; }; then
    boot_user_exit
    return $?
  fi
  boot_result_lock || return 0
  if [ "$(prop boot_token)" != "$AUTO_BOOT_TOKEN" ] || [ "$(prop boot_android)" = 1 ]; then boot_result_unlock; return 0; fi
  reason=failed_launch
  [ "${FRONTEND_CONFIRMED:-0}" != 1 ] || reason=ended_early
  detail=$(prop boot_detail)
  [ -n "$detail" ] || detail=system_start_failed
  boot_phase_write "$AUTO_BOOT_TOKEN" failed || :
  publish boot_pending 0; publish boot_cover 0
  publish boot_token ""; publish boot_android 0; publish boot_reason "$reason"
  setprop "$BOOT_ERROR_PROP" "$reason"
  setprop "$BOOT_DETAIL_PROP" "$detail"
  boot_outcome failed "$reason"
  setprop sys.andr36oid.boottarget android
  boot_result_unlock
  # A watcher can already have ended (or the old-rc test manager can own that
  # service). The terminating session must publish its own failure. Android's
  # receiver will post it later if the framework has not started yet.
  boot_notify_state || :
}

boot_exit_destination() {
  case "${1:-android}" in
    choosing) publish boot_android 0; publish boot_reason choosing; boot_outcome choosing user_exit ;;
    power_off) publish boot_android 0; publish boot_reason power_off; boot_outcome power_off user_exit ;;
    reboot) publish boot_android 0; publish boot_reason reboot; boot_outcome reboot user_exit ;;
    *) publish boot_android 1; publish boot_reason android; boot_outcome android user_exit; setprop sys.andr36oid.boottarget android ;;
  esac
}
boot_user_exit() {
  local token record phase failures destination=${1:-android}
  token=$(prop boot_token)
  [ -n "$token" ] && [ "$token" = "$(boot_id)" ] || return 0
  boot_result_lock || return 1
  record=$(cat "$BOOT_GUARD/phase" 2>/dev/null) || record=
  phase=$(field "$record" phase)
  if [ "$(field "$record" token)" != "$token" ] ||
     { [ "$phase" != running ] && [ "$phase" != waiting ]; }; then boot_result_unlock; return 0; fi
  boot_counter_select
  failures=$(getprop "$BOOT_ATTEMPT_FAIL_PROP")
  case "$phase:$failures" in waiting:2) failures=1 ;; *) failures=0 ;; esac
  setprop "$BOOT_ATTEMPT_FAIL_PROP" "$failures"
  boot_phase_write "$token" canceled || :
  publish boot_token ""; publish boot_pending 0; publish boot_cover 0
  setprop "$BOOT_ERROR_PROP" ""; setprop "$BOOT_DETAIL_PROP" ""
  boot_exit_destination "$destination"
  boot_result_unlock
}
boot_watch() {
  local token result
  if command -v direct_startup_guard >/dev/null && ! direct_startup_guard; then
    direct_failopen
    return $?
  fi
  token=$(prop boot_token); [ -n "$token" ] && [ "$token" = "$(boot_id)" ] || return 0
  result=$("$SUPPORT" autostart-watch "$BOOT_GUARD/phase" "$token" "${A36_BOOT_LAUNCH_WAIT_MS:-180000}" "${A36_BOOT_SUCCESS_MS:-30000}") || result=failed_launch
  [ "$result" != changed ] || return 0
  # Intentional exit/leave choice cancels the token while the publisher may
  # still hold result.lock. Do not turn that harmless overlap into recovery.
  if [ "$(prop boot_token)" != "$token" ] || [ "$(prop boot_android)" = 1 ]; then return 0; fi
  if ! boot_result_lock; then
    if [ "$(prop direct)" = 1 ]; then direct_failopen; return $?; fi
    # The publishing session still owns the nonblocking result lock. Once it
    # has opened Android, this watcher has no further gate to release.
    [ "$(getprop sys.andr36oid.framework.allowed)" != 1 ] || return 0
    return 1
  fi
  if [ "$(prop boot_token)" != "$token" ] || [ "$(prop boot_android)" = 1 ]; then boot_result_unlock; return 0; fi
  case "$result" in
    success)
      # The same success event as Android's completed boot. First visible
      # guest frame is committed before running; the watcher then proves 30s
      # of live guest health. Never synthesize Android BOOT_COMPLETED.
      if [ "$(prop direct)" = 1 ]; then
        if [ "$(prop direct_frame)" != 1 ]; then boot_result_unlock; return 1; fi
        setprop sys.andr36oid.boot_success 1 || { boot_result_unlock; return 1; }
      fi
      boot_counter_select; setprop "$BOOT_ATTEMPT_FAIL_PROP" 0
      setprop "$BOOT_ERROR_PROP" ""; setprop "$BOOT_DETAIL_PROP" ""; boot_outcome running
      log 'autostart: live session 30s; automatic failure history updated only for automatic boot';;
    failed_launch|ended_early)
      setprop "$BOOT_ERROR_PROP" "$result"; publish boot_pending 0
      publish boot_reason "$result"
      setprop "$BOOT_DETAIL_PROP" "$(prop boot_detail)"
      boot_outcome failed "$result"
      log "autostart: $result (armed failure count retained)";;
    changed) :;;
  esac
  boot_result_unlock
  if [ "$(prop direct)" = 1 ]; then
    case "$result" in failed_launch|ended_early) direct_failopen || : ;; esac
  fi
  boot_notify_state
}

boot_menu_choice() {
  BOOT_MENU_TARGET=; BOOT_MENU_MANUAL=0
  [ "$(getprop persist.andr36oid.subsystem.boot_menu)" = 1 ] || return 1
  local file record
  file=${A36_BOOT_MENU_STATE:-/dev/.andr36oid-boot-menu}
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  record=$(cat "$file") || return 1
  [ "$(field "$record" boot)" = "$(boot_id)" ] || return 1
  BOOT_MENU_TARGET=$(field "$record" target)
  BOOT_MENU_MANUAL=$(field "$record" manual)
  case "$BOOT_MENU_MANUAL" in 0|1) ;; *) return 1;; esac
  [ "$BOOT_MENU_TARGET" = android ] || valid_id "$BOOT_MENU_TARGET"
}
boot_menu_status() {
  publish boot_menu_state "$1"; publish boot_menu_detail "${2:-}"
  log "boot menu: state=$1 reason=${2:-}"
}
boot_menu_prepare() {
  [ "$(getprop persist.andr36oid.subsystem.boot_menu)" = 1 ] || { boot_menu_status disabled; return 0; }
  local file list id descriptor saved target label rotation result manual check info generation version system added
  added=
  boot_menu_status preparing
  # Setup and parental rules still own their first display. Record each skip.
  check=$("$DIRECT_HELPER" policy 2>&1) || { boot_menu_status skipped "$check"; return 0; }
  check=$("$DIRECT_HELPER" certified 2>&1) || { boot_menu_status skipped setup_certificate; return 0; }
  file=${A36_BOOT_MENU_STATE:-/dev/.andr36oid-boot-menu}
  if [ -e "$file" ] || [ -L "$file" ]; then
    if boot_menu_choice; then boot_menu_status shown; else boot_menu_status skipped state_unavailable; fi
    return 0
  fi
  list=$BOOT_GUARD.menu-list
  saved=android
  if [ "$(getprop persist.andr36oid.subsystem.default)" = subsystem ]; then
    saved=$(getprop "$BOOT_CONTAINER_PROP"); [ -n "$saved" ] || saved=$(getprop "$SELECT_PROP")
    [ -n "$saved" ] || saved=$(container_default_id) || saved=android
  fi
  printf 'android\tAndroid\n' > "$list" || { boot_menu_status skipped state_unavailable; return 0; }
  # A flasher-prepared LINUX partition may have no descriptor yet. Include its
  # manifest identity without a full catalog/provisioning pass or a default edit.
  if command -v prepared_boot_menu_info >/dev/null && info=$(prepared_boot_menu_info); then
    id=$(field "$info" source_id); generation=$(field "$info" generation)
    if valid_id "$id" && valid_id "$generation" && ! container_is_removed "$id" "$generation"; then
      descriptor=$(container_descriptor "$id") || descriptor=
      if [ -z "$descriptor" ]; then
        system=$(container_system "$info" 'LINUX partition')
        version=$(container_version "$info" 'LINUX partition' "$id" "$generation")
        descriptor=$(printf 'system=%s\nversion=%s\nkind=fullscreen\n' "$system" "$version")
      fi
      if [ "$(field "$descriptor" kind)" = fullscreen ]; then
        label=$(boot_container_label "$descriptor")
        printf '%s\t%s\n' "$id" "$label" >> "$list" || { boot_menu_status skipped state_unavailable; return 0; }
        added=$id
      fi
    fi
  fi
  for descriptor in "$CONTROL"/containers/*.conf; do
    [ -f "$descriptor" ] || continue
    id=${descriptor##*/};id=${id%.conf}
    [ "$id" = "$added" ] && continue
    descriptor=$(container_descriptor "$id") || continue
    [ "$(field "$descriptor" kind)" = fullscreen ] || continue
    [ "$(field "$descriptor" system)" != debian ] || continue
    label=$(boot_container_label "$descriptor")
    printf '%s\t%s\n' "$id" "$label" >> "$list" || { boot_menu_status skipped state_unavailable; return 0; }
  done
  rotation=$(getprop persist.andr36oid.subsystem.rotation)
  result=$(timeout -k 1 33 "$GUEST" --boot-menu "$list" "$saved" "$rotation" 2>>"$STATE/boot.log") || result=
  target=; manual=0
  IFS="$(printf '\t')" read -r target manual <<EOF_MENU_RESULT
$result
EOF_MENU_RESULT
  case "$manual" in 0|1) ;; *) target=; manual=0;; esac
  [ "$target" = android ] || valid_id "$target" || target=
  if [ -z "$target" ]; then boot_menu_status skipped menu_unavailable; else boot_menu_status shown; fi
  printf 'boot=%s\ntarget=%s\nmanual=%s\n' "$(boot_id)" "$target" "$manual" > "$file.tmp" && chmod 0600 "$file.tmp" && mv "$file.tmp" "$file" || boot_menu_status skipped state_unavailable
  rm -f "$list"
  return 0
}
