#!/system/bin/sh
# Sourced by the existing broker after its descriptor/image libraries.
BG_HOME=${A36_BG_HOME:-/data/misc/andr36oid-containers}
BG_INIT=${A36_BG_INIT:-/system/bin/andr36oid-container-init.sh}
BG_NS=${A36_BG_NSRUN:-/system/bin/andr36oid-nsrun}
BG_LEASES=${A36_CONTAINER_LOCKS:-$CONTROL/container-leases}
background_validate_setting() {
  case "$1:$2" in
    cpu_percent:10|cpu_percent:25|cpu_percent:50|cpu_percent:100|cpu_percent:200|boot:0|boot:1|memory_mb:64|memory_mb:128|memory_mb:256|memory_mb:384|memory_mb:512|bg_network:none|bg_network:host|bg_network:nat|bg_init:auto|bg_init:systemd|bg_init:procd|bg_init:openrc|bg_init:busybox|bg_init:sysv|bg_init:command|bg_removed:0|bg_removed:1) return 0;;
    name_hex:*) container_valid_hex "$2" 512; return $?;;
  esac
  case "$1" in
    bg_cpu_shares|bg_pids|bg_stop_seconds)
      case "$2" in ''|*[!0-9]*) return 2;; esac
      case "$1" in
        bg_cpu_shares) [ "$2" -ge 2 ] && [ "$2" -le 10240 ];;
        bg_pids) [ "$2" -ge 1 ] && [ "$2" -le 2048 ];;
        bg_stop_seconds) [ "$2" -ge 1 ] && [ "$2" -le 25 ];;
      esac; return $?;;
  esac
  return 2
}
background_exec() {
  # Never leak broker storage/configuration/lifetime locks into a daemon.
  A36_CONTAINER_HOME="$BG_HOME" A36_CONTAINER_LOCKS="$BG_LEASES" \
    A36_HISTORY_TRIGGER="${A36_HISTORY_TRIGGER:-app}" "$BG_INIT" "$@" 5>&- 6>&- 7>&- 8>&- 9>&-
}
background_raw_status() {
  valid_id "$1" || return 2
  [ -x "$BG_INIT" ] && [ -f "$BG_HOME/containers/$1/descriptor" ] || {
    printf 'format=1\nid=%s\nstatus=stopped\n' "$1"; return 0;
  }
  background_exec status "$1"
}
background_busy() {
  local status
  status=$(background_raw_status "$1") || return 0
  case "$(field "$status" status)" in starting|running|stopping|orphaned) return 0;; esac
  return 1
}
container_session_acquire() {
  valid_id "$1" || return 2
  [ "${BG_SESSION_LEASE_ID:-}" != "$1" ] || return 0
  [ -z "${BG_SESSION_LEASE_ID:-}" ] || return 3
  background_busy "$1" && return 3
  mkdir -p "$BG_LEASES" && chmod 0700 "$BG_LEASES" || return 1
  # FD 6 is reserved for fullscreen lifetime ownership; release workers use a
  # separate command path and background RPC children explicitly close it.
  exec 6>"$BG_LEASES/$1.lock"
  flock -n 6 6>&6 || { exec 6>&-; return 3; }
  BG_SESSION_LEASE_ID=$1
}
container_session_release() {
  [ -n "${BG_SESSION_LEASE_ID:-}" ] || return 0
  exec 6>&-
  BG_SESSION_LEASE_ID=
}
background_set_if_changed() {
  local current
  current=$(sed -n "s/^$2=//p" "$BG_HOME/containers/$1/descriptor") || return 1
  [ "$current" = "$3" ] || background_exec set "$1" "$2" "$3"
}
background_apply_settings() {
  local id record value key setting
  id=$1; record=$2
  for setting in memory_mb:memory_mb cpu_percent:cpu_percent bg_network:network bg_init:init bg_cpu_shares:cpu_shares bg_pids:pids bg_stop_seconds:stop_seconds; do
    key=${setting%:*}; value=$(field "$record" "$key")
    case "$key" in
      memory_mb) value=${value:-256};; bg_network) value=${value:-none};;
      cpu_percent) value=${value:-50};;
      bg_init) value=${value:-auto};; bg_cpu_shares|bg_pids) value=${value:-256};; bg_stop_seconds) value=${value:-20};;
    esac
    background_set_if_changed "$id" "${setting#*:}" "$value" || return 1
  done
  value=$(field "$record" name_hex)
  if [ -n "$value" ]; then
    value=$("$BG_NS" unhex "$value") || return 1
    background_set_if_changed "$id" name "$value" || return 1
  fi
  background_set_if_changed "$id" autostart "$(field "$record" boot)"
}
background_ensure() {
  local id record generation cached temporary rc
  id=$1; record=$(container_descriptor "$id") || return 1
  [ "$(field "$record" kind)" = background ] && [ "$(field "$record" bg_removed)" != 1 ] || return 2
  [ "$(field "$record" system)" != davos ] || return 2
  generation=$(field "$record" generation)
  if [ -f "$BG_HOME/containers/$id/descriptor" ]; then
    cached=$(sed -n 's/^catalog_generation=//p' "$BG_HOME/containers/$id/descriptor")
    [ "$cached" = "$generation" ] || { echo 'background: cached generation differs; explicit update required' >&2; return 4; }
  else
    mkdir -p "$BG_HOME" || return 1
    temporary=$(mktemp "$BG_HOME/.catalog-import.XXXXXX") || return 1
    # Publish the cached root with autostart off until all settings are applied.
    printf '%s\n' "$record" | sed '/^boot=/d' > "$temporary"
    background_exec create "$id" "$temporary" descriptor; rc=$?
    rm -f "$temporary"
    [ "$rc" = 0 ] || return "$rc"
    printf 'catalog_generation=%s\n' "$generation" >> "$BG_HOME/containers/$id/descriptor" || return 1
  fi
  background_apply_settings "$id" "$record"
}
background_start() {
  local id record
  id=$1; record=$(container_descriptor "$id") || return 1
  [ "$(field "$record" kind)" = background ] || return 2
  # A recorded fullscreen owner is authoritative even if the runner has no state.
  if [ "$(prop session)" = running ] && [ -r "$CONTROL/mounted-image" ]; then
    case "$(cat "$CONTROL/mounted-image")" in "$id":*) return 3;; esac
  fi
  background_ensure "$id" || return $?
  background_exec start "$id"
}
background_import() (
  # Import is a separate catalog transaction; it never acquires the fullscreen
  # operation lock or executes app-provided text.
  local id token requests file record source_hex name_hex source temporary system version network
  id=$1; token=$2
  valid_id "$id" || return 2
  [ "${#token}" = 32 ] && case "$token" in *[!0-9a-f]*) false;; *) true;; esac || return 2
  requests=${A36_CONTAINER_REQUESTS:-/data/user/0/org.andr36oid.subsystemsetup/files}
  file=$requests/container-import-$token.conf
  [ -f "$file" ] && [ ! -L "$file" ] && [ "$(stat -c %s "$file")" -le 16384 ] || return 2
  record=$(cat "$file") || return 2
  rm -f "$file"
  [ "$(field "$record" format)" = 1 ] && [ "$(field "$record" id)" = "$id" ] && [ "$(field "$record" kind)" = background ] || return 2
  system=$(field "$record" system);case "$system" in ''|other) system=other;; openwrt|debian) ;; *) return 2;; esac
  version=$(field "$record" version);case "$version" in *[!a-zA-Z0-9._+-]*) return 2;; esac
  [ "${#version}" -le 64 ] || return 2
  network=none;[ "$system" != openwrt ] || network=nat
  source_hex=$(field "$record" source_path_hex); name_hex=$(field "$record" name_hex)
  [ -n "$source_hex" ] && container_valid_hex "$source_hex" 8192 && container_valid_hex "$name_hex" 512 || return 2
  source=$("$BG_NS" unhex "$source_hex") || return 2
  case "$source" in /*) :;; *) return 2;; esac
  [ -f "$source" ] || return 2
  if container_local_davos "" "${source##*/}"; then return 2; fi
  mkdir -p "$BG_HOME" "$CONTROL/containers" || return 1
  exec 8>"$BG_HOME/catalog.lock"; flock -n 8 8>&8 || return 3
  [ ! -e "$CONTROL/containers/$id.conf" ] && [ ! -L "$CONTROL/containers/$id.conf" ] && [ ! -e "$BG_HOME/containers/$id" ] || return 3
  temporary=$(mktemp "$CONTROL/containers/.background-import.XXXXXX") || return 1
  trap 'rm -f "$temporary"' EXIT
  printf 'format=1\nid=%s\nsystem=%s\nversion=%s\nname_hex=%s\nkind=background\ndefault=0\nboot=0\nmemory_mb=256\ncpu_percent=50\ntransport=file\nsource_path_hex=%s\ngeneration=%s\nportmaster=0\nrevision=0\norigin=own\nbg_network=%s\nbg_init=auto\nbg_cpu_shares=256\nbg_pids=256\nbg_stop_seconds=20\nbg_removed=0\n' "$id" "$system" "$version" "$name_hex" "$source_hex" "$id" "$network" > "$temporary" || return 1
  chmod 0600 "$temporary" || return 1
  background_exec create "$id" "$temporary" descriptor || return $?
  record=$(cat "$temporary")
  if ! { printf 'catalog_generation=%s\n' "$id" >> "$BG_HOME/containers/$id/descriptor" &&
      background_apply_settings "$id" "$record" && "$SUPPORT" fsync "$temporary" &&
      mv "$temporary" "$CONTROL/containers/$id.conf"; }; then
    background_exec remove "$id" || :
    return 1
  fi
  "$SUPPORT" fsync "$CONTROL/containers" || return 1
  background_exec publish "$id"
)
background_boot() {
  local file id record status rc=0
  [ -x "$BG_INIT" ] || return 0
  for file in "$CONTROL"/containers/*.conf; do
    [ -f "$file" ] || continue
    id=${file##*/}; id=${id%.conf}; valid_id "$id" || continue
    record=$(container_descriptor "$id") || continue
    [ "$(field "$record" kind)" = background ] && [ "$(field "$record" boot)" = 1 ] && [ "$(field "$record" bg_removed)" != 1 ] || continue
    status=$(background_raw_status "$id") || { rc=1; continue; }
    [ "$(field "$status" status)" != running ] || continue
    A36_HISTORY_TRIGGER=boot background_start "$id" || rc=1
  done
  return "$rc"
}
background_edit() {
  local id action value record key previous old_locked rc=0
  id=$1; action=$2; value=$3
  record=$(container_descriptor "$id") || return 1
  [ "$(field "$record" kind)" = background ] || return 2
  case "$action" in bg_start|bg_stop|bg_remove) [ -z "$value" ] || return 2;; *) background_validate_setting "$action" "$value" || return 2;; esac
  mkdir -p "$BG_HOME" "$BG_LEASES" || return 1
  exec 8>"$BG_HOME/catalog.lock"
  flock -n 8 8>&8 || { exec 8>&-; return 3; }
  old_locked=${BG_CATALOG_LOCKED:-0}; BG_CATALOG_LOCKED=1
  case "$action" in
    bg_start) [ -z "$value" ] && background_start "$id" || rc=$?;;
    bg_stop) [ -z "$value" ] && background_exec stop "$id" || rc=$?;;
    bg_remove)
      if [ -n "$value" ] || [ "$(container_running_state "$id")" != stopped ] || [ "$(field "$record" default)" = 1 ]; then rc=3
      else
        exec 6>"$BG_LEASES/$id.lock"
        if flock -n 6 6>&6; then
          [ ! -f "$BG_HOME/containers/$id/descriptor" ] || background_exec remove "$id" || rc=$?
          [ "$rc" != 0 ] || container_configure "$id" bg_removed 1 || rc=$?
        else rc=3; fi
        exec 6>&-
      fi;;
    boot|memory_mb|cpu_percent|name_hex|bg_network|bg_init|bg_cpu_shares|bg_pids|bg_stop_seconds)
      # Validate and update a projection before changing canonical descriptor data.
      previous=$(field "$record" "$action")
      if [ "$action" = boot ] && [ "$value" = 1 ]; then background_ensure "$id" || rc=$?; fi
      if [ "$rc" = 0 ] && [ -f "$BG_HOME/containers/$id/descriptor" ]; then
        case "$action" in boot) key=autostart;; name_hex) key=name; value=$("$BG_NS" unhex "$value") || rc=2;; bg_*) key=${action#bg_};; *) key=$action;; esac
        if [ "$rc" = 0 ]; then background_exec set "$id" "$key" "$value" || rc=$?; fi
      fi
      if [ "$rc" = 0 ]; then container_configure "$id" "$action" "$3" || rc=$?; fi;;
    *) rc=2;;
  esac
  [ ! -f "$BG_HOME/containers/$id/descriptor" ] || background_exec publish "$id" >/dev/null 2>&1 || :
  BG_CATALOG_LOCKED=$old_locked
  exec 8>&-
  return "$rc"
}
background_catalog_append() {
  local file id record root bytes generation name
  # Cached roots remain visible after their original import card is removed.
  for file in "$CONTROL"/containers/*.conf; do
    [ -f "$file" ] || continue
    id=${file##*/}; id=${id%.conf}; valid_id "$id" || continue
    record=$(container_descriptor "$id") || continue
    [ "$(field "$record" kind)" = background ] && [ "$(field "$record" bg_removed)" != 1 ] || continue
    root=$BG_HOME/containers/$id/root.img
    [ -f "$root" ] || root=$BG_HOME/containers/$id/root
    [ -e "$root" ] || continue
    generation=$(field "$record" generation)
    name=$(field "$record" system); name=${name:-other}
    bytes=$("$BG_NS" tree-bytes "$root") || return 1
    # Existing producer de-duplicates rows and keeps the canonical descriptor.
    container_catalog_add_cached "$id" "$name" "$BG_HOME" "$bytes" 0 1 "$generation" "" "$root" file || return 1
  done
}
background_before_unstage() {
  [ ! -x "$BG_INIT" ] || background_exec cancel-imports || return 1
  # Production roots/state are internal snapshots, independent of vold reset.
  case "$BG_HOME" in /data/misc/andr36oid-containers|/data/local/tmp/*) return 0;; esac
  [ ! -x "$BG_INIT" ] || background_exec drain
}
background_shutdown() { [ ! -x "$BG_INIT" ] || background_exec drain; }

background_import_cli() (
  # The adb entry uses the same consumed request and canonical catalog as Add.
  local source system version name token id requests result=0
  source=$1;system=${2:-other};version=${3:-};name=${4:-${1##*/}}
  [ "$(id -u)" = 0 ] && [ -f "$source" ] || return 2
  case "$source" in /*) ;; *) return 2;; esac
  case "$system" in other|openwrt|debian) ;; *) return 2;; esac
  token=$(cat /proc/sys/kernel/random/uuid | tr -d '-') || return 1
  id=$(printf '%s' "$token" | sha256sum | cut -d' ' -f1)
  valid_id "$id" || return 1
  mkdir -p "$CONTROL" || return 1
  requests=$(mktemp -d "$CONTROL/.background-cli.XXXXXX") || return 1
  trap 'rm -rf "$requests"' EXIT
  printf 'format=1\nid=%s\nkind=background\nsystem=%s\nversion=%s\nsource_path_hex=%s\nname_hex=%s\n' \
    "$id" "$system" "$version" "$(hex_name "$source")" "$(hex_name "$name")" > "$requests/container-import-$token.conf" || return 1
  A36_CONTAINER_REQUESTS="$requests" background_import "$id" "$token" || result=$?
  [ "$result" = 0 ] || return "$result"
  if [ "$(prop session)" != running ] && command -v scan_images >/dev/null; then scan_images || :; fi
  printf 'container_id=%s\n' "$id"
)
background_set_cli() {
  local id key value
  id=$1;key=$2;value=$3
  [ "$key" != name ] || { key=name_hex;value=$(hex_name "$value"); }
  background_edit "$id" "$key" "$value" || return $?
  if [ "$(prop session)" != running ] && command -v scan_images >/dev/null; then scan_images || :; fi
}
