#!/system/bin/sh
# Bounded structured start history; never source records or parse raw logs in UI.
ATTEMPT_ID=
attempt_helper() {
  local helper
  helper=${A36_DIRECT_HELPER:-/system/bin/andr36oid-direct}
  [ -x "$helper" ] || return 1
  timeout -k 1 2 "$helper" attempt "$@"
}
attempt_call() {
  # Publish the first cause even when persistent history is unavailable. The
  # fallback notification must agree with the record, not a later generic exit.
  if [ "$1" = fail ] && [ -z "${ATTEMPT_FAILURE_CAUSE:-}" ]; then
    ATTEMPT_FAILURE_CAUSE=$2
    if command -v publish >/dev/null; then publish boot_detail "$2" || :; fi
  fi
  [ -n "${ATTEMPT_ID:-}" ] || return 0
  local command
  command=$1; shift
  attempt_helper "$command" "$STATE" "$ATTEMPT_ID" "$@" >/dev/null 2>&1 || log 'start history update unavailable'
  return 0
}
attempt_begin() {
  local trigger id descriptor name existing
  trigger=$1; id=${2:-$(getprop "$SELECT_PROP")}
  if [ -n "${ATTEMPT_ID:-}" ]; then return 0; fi
  if [ "$trigger" != app ]; then
    existing=$(prop attempt)
    if [ -n "$existing" ] && attempt_helper adopt "$STATE" "$existing" >/dev/null 2>&1; then ATTEMPT_ID=$existing; return 0; fi
  fi
  descriptor=$(container_descriptor "$id") || descriptor=
  name=$(boot_container_label "$descriptor")
  ATTEMPT_ID=$(attempt_helper begin "$STATE" "$id" "$name" "$trigger" 2>/dev/null) || ATTEMPT_ID=
  [ -z "$ATTEMPT_ID" ] || publish attempt "$ATTEMPT_ID"
  attempt_call step 1 begin starting
}
attempt_boot_begin() {
  local trigger=boot
  [ "${1:-0}" != 1 ] || trigger=start_held
  if command -v boot_menu_choice >/dev/null && boot_menu_choice; then trigger=start_menu; fi
  attempt_begin "$trigger" "${2:-$(getprop "$SELECT_PROP")}"
}
attempt_session_begin() {
  [ "${cmd:-}" != setup ] || return 0
  local trigger=app
  if [ -z "${AUTO_BOOT_TOKEN:-}" ]; then publish boot_detail ""; fi
  if [ -n "${AUTO_BOOT_TOKEN:-}" ]; then
    trigger=boot; [ "$(prop boot_override)" != 1 ] || trigger=start_held
  fi
  attempt_begin "$trigger" "${A36_ONCE_ID:-$(getprop "$SELECT_PROP")}"
  [ "${A36_DIRECT_BOOT:-0}" = 1 ] || attempt_call step 1 end ok
}
attempt_phase_begin() {
  local step
  case "$1" in
    rootfs|games-mounts) step=2 ;;
    roms-provision|core-mounts|executable-repair|tools-mount|chroot-prep|policy) step=3 ;;
    handoff) step=4 ;;
    hardware-snapshot|native-input|input-tags|audio-admission|mute-admission) step=6 ;;
    network|network-refresh) step=7 ;;
    *) return 0 ;;
  esac
  # The record describes seven user steps, not every implementation phase.
  # Keep one durable start per step and its final end; failures still publish
  # immediately. This avoids repeated JSON/fsync/process work on warm starts.
  if [ "$step" = 7 ] && [ "${A36_DIRECT_BOOT:-0}" = 1 ]; then return 0; fi
  if [ "$step" = 2 ] && [ "${A36_DIRECT_BOOT:-0}" = 1 ]; then return 0; fi
  case "$step" in
    2) [ "${ATTEMPT_STORAGE_STARTED:-0}" != 1 ] || return 0; ATTEMPT_STORAGE_STARTED=1 ;;
    3) [ "${ATTEMPT_FILES_STARTED:-0}" != 1 ] || return 0; ATTEMPT_FILES_STARTED=1 ;;
    6) [ "${ATTEMPT_HARDWARE_STARTED:-0}" != 1 ] || return 0; ATTEMPT_HARDWARE_STARTED=1 ;;
  esac
  attempt_call step "$step" begin starting
}
attempt_phase_end() {
  local step cause result=ok
  case "$1" in
    rootfs|games-mounts) step=2; cause=storage_open_failed ;;
    roms-provision|core-mounts|executable-repair|tools-mount|chroot-prep|policy) step=3; cause=private_files_failed ;;
    handoff) step=4; cause=screen_unavailable ;;
    hardware-snapshot|native-input|input-tags|audio-admission|mute-admission) step=6; cause=audio_input_failed ;;
    network|network-refresh) step=7; cause=network_start_failed ;;
    *) return 0 ;;
  esac
  [ "$2" = 0 ] || result=failed
  # The asynchronous direct Wi-Fi worker owns step7, including offline notes.
  if [ "$step" = 7 ] && [ "${A36_DIRECT_BOOT:-0}" = 1 ]; then return 0; fi
  if [ "$result" = ok ]; then
    case "$1" in games-mounts|policy|handoff|mute-admission|network|network-refresh) :;; *) return 0;; esac
  fi
  attempt_call step "$step" end "$result"
  if [ "$result" = failed ]; then
    if [ "$step" = 7 ]; then attempt_call note "$cause"
    else
      case "$(prop boot_detail)" in missing_init|missing_frontend) cause=$(prop boot_detail);; invalid_root) cause=no_rootfs;; esac
      attempt_call fail "$cause"
    fi
  fi
}
attempt_finish() {
  local rc outcome=completed action=android ended_by=back_to_android
  rc=$1
  case "${direct_power:-}" in shutdown) action=power_off; ended_by=power_off ;; reboot) action=reboot; ended_by=reboot ;; esac
  if [ "$rc" != 0 ] && [ "${SESSION_USER_EXIT:-0}" = 1 ]; then
    [ "${FRONTEND_CONFIRMED:-0}" = 1 ] || outcome=cancelled
  elif [ "$rc" != 0 ]; then
    outcome=failed
    ended_by=fallback
    # Failed before the framework was stopped: Android never went away, nothing was started again.
    [ "${ATTEMPT_HANDED_OFF:-0}" = 1 ] || action=android_running
    attempt_call fail system_start_failed
  fi
  local raw_log=subsystem.log
  [ "${SESSION_OWNED:-0}" != 1 ] || raw_log=boot.log
  attempt_call end "$outcome" "$action" "$ended_by" "$raw_log"
}
