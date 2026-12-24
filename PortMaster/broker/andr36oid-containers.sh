#!/system/bin/sh
# Container descriptors and private release content. Records are data, never sourced.
container_valid_system() { case "$1" in darkos|darkosre|darkosen|davos|arkos|arkos4clone|darkos4clone|mustardos|openwrt|debian|other) return 0 ;; *) return 1 ;; esac; }
container_valid_hex() {
  [ "${#1}" -le "$2" ] && [ "$((${#1}%2))" = 0 ] && case "$1" in *[!0-9a-f]*) false ;; *) true ;; esac
}
container_descriptor() {
  valid_id "$1" || return 1
  local file size record helper
  helper=${DIRECT_HELPER:-/system/bin/andr36oid-direct}
  # Read and validate the whole small record once. The shell fallback supports
  # host fixtures and legacy environments without the native helper.
  if [ -x "$helper" ]; then "$helper" descriptor-read "$CONTROL/containers/$1.conf" "$1"; return $?; fi
  file="$CONTROL/containers/$1.conf"
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  size=$(stat -c %s "$file") || return 1
  [ "$size" -le 16384 ] || return 1
  record=$(cat "$file") || return 1
  [ "$(field "$record" format)" = 1 ] && [ "$(field "$record" id)" = "$1" ] || return 1
  container_valid_system "$(field "$record" system)" || return 1
  valid_id "$(field "$record" generation)" || return 1
  case "$(field "$record" version)" in *[!a-zA-Z0-9._+-]*) return 1 ;; esac
  case "$(field "$record" transport)" in file|partition) ;; *) return 1 ;; esac
  case "$(field "$record" default):$(field "$record" boot)" in 0:0|0:1|1:0|1:1) ;; *) return 1 ;; esac
  container_valid_hex "$(field "$record" source_path_hex)" 8192 || return 1
  case "$(field "$record" kind)" in fullscreen|background) ;; *) return 1 ;; esac
  container_valid_hex "$(field "$record" name_hex)" 512 || return 1
  local bg_key bg_value
  for bg_key in bg_network bg_init bg_cpu_shares bg_pids bg_stop_seconds bg_removed; do
    bg_value=$(field "$record" "$bg_key")
    [ -z "$bg_value" ] || background_validate_setting "$bg_key" "$bg_value" || return 1
  done
  case "$(field "$record" retroarch_sync)" in ''|0|1) ;; *) return 1;; esac
  printf '%s\n' "$record"
}
# Only a local image. Optimize records carry version=1 (the schema), which
# otherwise looks like a legacy release. Never reinterpret a release record.
container_local_davos() {
  local candidate="$2"
  if [ -n "$1" ]; then
    case "$1" in *source_name=*) ;; *) return 1;; esac
    [ "$(field "$1" origin)" != release ] && [ -z "$(field "$1" darkosen)" ] || return 1
    candidate=$(field "$1" source_name)
  fi
  case "$candidate" in *[Dd][Aa][Vv][Oo][Ss]*) return 0;; *) return 1;; esac
}
# A renamed local image: its mounted rootfs names itself (provisioning only).
container_rootfs_davos() {
  local path host=
  [ -n "${ROOT:-}" ] && path=$(root_path "$ROOT" /etc/hostname) && [ -f "$path" ] || return 1
  { IFS= read -r host < "$path"; } 2>/dev/null || :
  [ "$host" = DavOS-R36 ]
}
# record, id, generation: only the row whose rootfs was seen in this launch.
container_record_rootfs_davos() {
  [ -n "${CONTAINER_ROOTFS_DAVOS_ID:-}" ] && [ "$CONTAINER_ROOTFS_DAVOS_ID" = "$2:$3" ] &&
    [ "$(field "$1" origin)" != release ] && [ -z "$(field "$1" darkosen)" ]
}
# The one DavOS rule for graphics, naming and session policy: the descriptor,
# a local file name, or the mounted rootfs's /etc/hostname.
davos_rootfs() {
  local source="${SOURCE:-${IMAGE:-}}"
  [ "$(field "${CONTAINER_DESCRIPTOR:-}" system)" = davos ] && return 0
  container_local_davos "${RECORD:-}" "${source##*/}" && return 0
  container_rootfs_davos
}
container_system() {
  local system name
  system=$(field "$1" distribution | tr '[:upper:]' '[:lower:]')
  if container_valid_system "$system"; then printf '%s\n' "$system"; return 0; fi
  if container_local_davos "$1" "$2"; then echo davos; return 0; fi
  # A legacy release record without distribution is always dArkOSen.
  if [ -n "$(field "$1" darkosen)" ] || [ -n "$(field "$1" version)" ]; then echo darkosen; return 0; fi
  name=$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')
  case "$name" in
    *darkosen*) echo darkosen ;; *darkosre*) echo darkosre ;;
    *mustardos*) echo mustardos ;;
    # "darkos4clone" also contains "arkos4clone" and "darkos": test it first.
    *darkos4clone*) echo darkos4clone ;; *arkos4clone*) echo arkos4clone ;;
    *darkos*) echo darkos ;; *arkos*) echo arkos ;;
    *openwrt*) echo openwrt ;; debian*) echo debian ;; *) echo other ;;
  esac
}
container_version() {
  local version
  version=$(field "$1" darkosen)
  [ -n "$version" ] || version=$(printf '%s' "$2" | grep -oE '[0-9]{8}' | head -n 1)
  if [ -z "$version" ] && valid_id "$3" && valid_id "$4"; then
    version=$(head -n 1 "$CONTROL/versions/$3-$4-native1" 2>/dev/null | tr -d '\r') || version=
  fi
  case "$version" in *[!a-zA-Z0-9._+-]*) version= ;; esac
  [ "${#version}" -le 64 ] || version=
  printf '%s\n' "$version"
}
container_write_descriptor_unlocked() {
  # id, generation, release record, source name, transport, source path
  valid_id "$1" && valid_id "$2" || return 1
  [ ! -f "$CONTROL/removals/$1/ready" ] || return 1
  case "$5" in file|partition) ;; *) return 1 ;; esac
  local id generation record name transport path old system version kind name_hex boot memory cpu default temporary text explicit portmaster revision origin retroarch_sync
  id=$1; generation=$2; record=$3; name=$4; transport=$5; path=$6
  local helper
  helper=${DIRECT_HELPER:-/system/bin/andr36oid-direct}
  if [ -x "$helper" ] && text=$(printf '%s\n' "$record" | "$helper" descriptor-cache read "$CONTROL/containers/$id.conf" "$id" "$generation" "$name" "$transport" "$path" 2>/dev/null); then
    # A cached row from before the rootfs was seen cannot know its host name.
    # One that says davos against the mounted rootfs is inferred again below.
    case "$id:$generation" in
      "${CONTAINER_ROOTFS_DAVOS_ID:-}") [ "$(field "$text" system)" = davos ] ;;
      "${CONTAINER_ROOTFS_OTHER_ID:-}") [ "$(field "$text" system)" != davos ] ;;
      *) true ;;
    esac && {
      CONTAINER_DESCRIPTOR=$text
      return 0
    }
  fi
  if [ -e "$CONTROL/containers/$id.conf" ] || [ -L "$CONTROL/containers/$id.conf" ]; then
    old=$(container_descriptor "$id") || return 1
  else old=; fi
  local old_key old_line old_system= old_generation= old_version= old_kind= old_name_hex= old_boot= old_memory_mb= old_cpu_percent= old_default= old_portmaster= old_retroarch_sync= old_bg_network= old_bg_init= old_bg_cpu_shares= old_bg_pids= old_bg_stop_seconds= old_bg_removed=
  while IFS= read -r old_line; do
    old_key=${old_line%%=*}
    case "$old_key" in
      system) old_system=${old_line#*=} ;;
      generation) old_generation=${old_line#*=} ;;
      version) old_version=${old_line#*=} ;;
      kind) old_kind=${old_line#*=} ;;
      name_hex) old_name_hex=${old_line#*=} ;;
      boot) old_boot=${old_line#*=} ;;
      memory_mb) old_memory_mb=${old_line#*=} ;;
      cpu_percent) old_cpu_percent=${old_line#*=} ;;
      default) old_default=${old_line#*=} ;;
      portmaster) old_portmaster=${old_line#*=} ;;
      retroarch_sync) old_retroarch_sync=${old_line#*=} ;;
      bg_network) old_bg_network=${old_line#*=} ;;
      bg_init) old_bg_init=${old_line#*=} ;;
      bg_cpu_shares) old_bg_cpu_shares=${old_line#*=} ;;
      bg_pids) old_bg_pids=${old_line#*=} ;;
      bg_stop_seconds) old_bg_stop_seconds=${old_line#*=} ;;
      bg_removed) old_bg_removed=${old_line#*=} ;;
    esac
  done <<EOF_OLD_DESCRIPTOR
$old
EOF_OLD_DESCRIPTOR
  # An inherited davos label belongs to the generation it was seen in, and the
  # mounted rootfs overrules it (a local name with DavOS in it still counts).
  if [ "$old_system" = davos ] && [ "$transport" = file ] &&
     { [ "$old_generation" != "$generation" ] || [ "${CONTAINER_ROOTFS_OTHER_ID:-}" = "$id:$generation" ]; }; then old_system=; fi
  system=$old_system
  explicit=$(field "$record" distribution | tr '[:upper:]' '[:lower:]')
  if [ -n "$explicit" ]; then
    container_valid_system "$explicit" || return 1
    system=$explicit
    if [ "$transport" = partition ] && [ -n "$old_system" ] && [ "$old_system" != "$system" ]; then
      # Another system replaced it on the partition: its name and choices went with it
      old_name_hex=; old_kind=; old_boot=; old_retroarch_sync=0
    fi
  elif [ "$transport" = file ] && { container_local_davos "$record" "$name" || container_record_rootfs_davos "$record" "$id" "$generation"; }; then
    system=davos
  elif [ -n "$(field "$record" darkosen)" ] || [ -n "$(field "$record" version)" ]; then system=darkosen
  else
    # Repair a filename guess written before these three ids were supported.
    # In particular dArkOS4Clone used to be guessed as dArkOS. Explicit release
    # metadata and all established dArkOS-family descriptors keep their rules.
    local inferred
    inferred=$(container_system "" "$name")
    case "$inferred" in
      arkos|arkos4clone|darkos4clone|mustardos) system=$inferred;;
    esac
  fi
  [ -n "$system" ] || system=$(container_system "$record" "$name")
  # Old prepared-card manifests came only from the public dArkOSen source.
  if [ -z "$explicit" ] && [ -z "${old_system}" ] &&
     [ "$transport" = partition ] && [ -n "$(field "$record" darkosen)" ]; then system=darkosen; fi
  version=$(container_version "$record" "$name" "$id" "$generation")
  if [ -z "$version" ] && [ "${old_generation}" = "$generation" ]; then version=${old_version}; fi
  kind=${old_kind}
  [ "$system" != davos ] || kind=fullscreen
  [ -n "$kind" ] || { kind=fullscreen; [ "$system" != openwrt ] || kind=background; }
  name_hex=${old_name_hex}
  boot=${old_boot}; case "$boot" in 0|1) ;; *) boot=0 ;; esac
  memory=${old_memory_mb}; case "$memory" in 64|128|256|384|512) ;; *) memory=256 ;; esac
  cpu=${old_cpu_percent}; case "$cpu" in 10|25|50|100|200) ;; *) cpu=50 ;; esac
  default=${old_default}; case "$default" in 0|1) ;; *) default=0 ;; esac
  portmaster=${old_portmaster}
  case "$portmaster" in 0|1) ;; *) portmaster=0 ;; esac
  [ "${old_generation}" = "$generation" ] || portmaster=0
  revision=$(field "$record" revision);case "$revision" in ''|*[!0-9]*) revision=0;;esac
  origin=$(field "$record" origin);[ "$origin" = release ] || origin=own
  retroarch_sync=${old_retroarch_sync}
  case "$retroarch_sync" in 0|1) ;; *)
    retroarch_sync=0
    # Keep the pre-container opt-in with the existing default. Other roots and
    # later installs do not silently inherit that permission.
    if [ "$id" = "$(getprop "$SELECT_PROP")" ] &&
       [ "$(getprop persist.andr36oid.sync.retroarch)" = 1 ]; then retroarch_sync=1; fi;;
  esac
  text=$(printf 'format=1\nid=%s\nsystem=%s\nversion=%s\nname_hex=%s\nkind=%s\ndefault=%s\nboot=%s\nmemory_mb=%s\ncpu_percent=%s\ntransport=%s\nsource_path_hex=%s\ngeneration=%s\nportmaster=%s\nrevision=%s\norigin=%s\n' \
    "$id" "$system" "$version" "$name_hex" "$kind" "$default" "$boot" "$memory" "$cpu" "$transport" "$(hex_name "$path")" "$generation" "$portmaster" "$revision" "$origin")
  text=$(printf '%s\nretroarch_sync=%s' "$text" "$retroarch_sync")
  local bg_key bg_value
  for bg_key in bg_network bg_init bg_cpu_shares bg_pids bg_stop_seconds bg_removed; do
    case "$bg_key" in
      bg_network) bg_value=$old_bg_network;; bg_init) bg_value=$old_bg_init;;
      bg_cpu_shares) bg_value=$old_bg_cpu_shares;; bg_pids) bg_value=$old_bg_pids;;
      bg_stop_seconds) bg_value=$old_bg_stop_seconds;; bg_removed) bg_value=$old_bg_removed;;
    esac
    if [ -z "$bg_value" ]; then
      case "$bg_key" in bg_network) bg_value=none; [ "$system" != openwrt ] || bg_value=nat;;
        bg_init) bg_value=auto;; bg_cpu_shares|bg_pids) bg_value=256;; bg_stop_seconds) bg_value=20;; bg_removed) bg_value=0;; esac
    fi
    text=$(printf '%s\n%s=%s' "$text" "$bg_key" "$bg_value")
  done
  if [ "$text" != "$old" ]; then
    mkdir -p "$CONTROL/containers" && chmod 0700 "$CONTROL/containers" || return 1
    [ ! -L "$CONTROL/containers/$id.conf" ] || return 1
    temporary=$(mktemp "$CONTROL/containers/.descriptor.XXXXXX") || return 1
    if ! { printf '%s\n' "$text" > "$temporary" && chmod 0600 "$temporary" &&
      "$SUPPORT" fsync "$temporary" && mv -f "$temporary" "$CONTROL/containers/$id.conf" && "$SUPPORT" fsync "$CONTROL/containers"; }; then
      rm -f "$temporary"; return 1
    fi
  fi
  CONTAINER_DESCRIPTOR=$text
  if [ -x "$helper" ]; then
    printf '%s\n' "$record" | "$helper" descriptor-cache remember "$CONTROL/containers/$id.conf" "$id" "$generation" "$name" "$transport" "$path" >/dev/null 2>&1 || :
  fi
}
container_configure_unlocked() {
  local record temporary key value
  record=$(container_descriptor "$1") || return 1
  [ ! -f "$CONTROL/removals/$1/ready" ] || return 1
  key=$2; value=$3
  if [ "$key:$value" = kind:background ] && [ "$(field "$record" system)" = davos ]; then return 2; fi
  case "$key" in bg_network|bg_init|bg_cpu_shares|bg_pids|bg_stop_seconds|bg_removed)
    background_validate_setting "$key" "$value" || return 2;;
  *)
  case "$key:$value" in
    retroarch_sync:0|retroarch_sync:1|portmaster:0|portmaster:1|kind:fullscreen|kind:background|boot:0|boot:1|default:0|default:1|memory_mb:64|memory_mb:128|memory_mb:256|memory_mb:384|memory_mb:512|cpu_percent:10|cpu_percent:25|cpu_percent:50|cpu_percent:100|cpu_percent:200) ;;
    name_hex:*) container_valid_hex "$value" 512 || return 2 ;;
    *) return 2 ;;
  esac
  ;;
  esac
  [ "$(field "$record" "$key")" != "$value" ] || return 0
  temporary=$(mktemp "$CONTROL/containers/.descriptor.XXXXXX") || return 1
  if printf '%s\n' "$record" | awk -v key="$key" -v value="$value" 'index($0,key "=")==1 {$0=key "=" value;found=1} {print} END {if(!found)print key "=" value}' > "$temporary" &&
     chmod 0600 "$temporary" && "$SUPPORT" fsync "$temporary" && mv -f "$temporary" "$CONTROL/containers/$1.conf" && "$SUPPORT" fsync "$CONTROL/containers"; then return 0; fi
  rm -f "$temporary"; return 1
}
container_running_state() {
  local family generation active state pid start boot status
  if [ "$(prop session)" = running ] && [ -r "$CONTROL/mounted-image" ]; then
    IFS=: read -r family generation active < "$CONTROL/mounted-image"
    if [ "$family" = "$1" ]; then
      if [ -f "$STATE/session.handoff" ]; then echo running; else echo starting; fi
      return 0
    fi
  fi
  if command -v background_raw_status >/dev/null && [ -x "$BG_INIT" ]; then
    state=$(background_raw_status "$1") || { echo error; return; }
    status=$(field "$state" status)
    case "$status" in orphaned|failed|unknown) echo error;; starting|running|stopping|stopped) printf '%s\n' "$status";; *) echo error;; esac
    return
  fi
  state="$CONTROL/background/$1/state"
  if [ -f "$state" ] && [ ! -L "$state" ]; then
    state=$(cat "$state")
    pid=$(field "$state" pid); start=$(field "$state" process_start); boot=$(field "$state" boot)
    case "$pid:$start" in *[!0-9:]*|:*|*:) ;; *)
      if [ "$boot" = "$(boot_id)" ] && [ "$(process_start "$pid")" = "$start" ]; then
        status=$(field "$state" status)
        case "$status" in starting|running|stopping) printf '%s\n' "$status"; return 0 ;; esac
      fi ;;
    esac
  fi
  echo stopped
}
container_launch_selection() {
  # Consume the one-shot request once; never change the persistent default.
  A36_ONCE_ID=$(prop once_id)
  publish once_id "" || return 1
  [ -z "$A36_ONCE_ID" ] || valid_id "$A36_ONCE_ID" || return 2
}
container_default_id() {
  local id
  [ -r "$STATE/containers.tsv" ] || return 1
  id=$(awk -F '\t' '!/^[#]/ && $9=="fullscreen" && $12==1 {if(found++)exit 2;id=$1} END {if(found==1)print id;else exit 1}' "$STATE/containers.tsv") || return 1
  valid_id "$id" || return 1
  printf '%s\n' "$id"
}
container_content_path() {
  valid_id "$1" && valid_id "$2" || return 1
  printf '%s/images/%s/%s/native1/content\n' "$STATE" "$1" "$2"
}
container_mark_unusable() {
  valid_id "$1" && valid_id "$2" || return 1
  mkdir -p "$CONTROL/unusable" && : > "$CONTROL/unusable/$1-$2" || return 1
  [ -f "$STATE/containers.tsv" ] || return 0
  local temporary
  temporary=$(mktemp "$STATE/.unusable.XXXXXX") || return 1
  # Publish the known failure now; do not wait for another full catalog scan.
  if awk -F '\t' -v OFS='\t' -v id="$1" -v gen="$2" '
    $1==id && $19==gen {$6=0;$11="error";$12=0;$25=0} {print}
  ' "$STATE/containers.tsv" > "$temporary" && chmod 0644 "$temporary" &&
      mv -f "$temporary" "$STATE/containers.tsv"; then return 0; fi
  rm -f "$temporary"; return 1
}
container_usable() {
  # Validation belongs to a content generation; replacing the root permits retry.
  [ ! -f "$CONTROL/unusable/$1-$2" ]
}
container_catalog_begin() {
  CONTAINER_CATALOG_BUSY=0
  CONTAINER_CATALOG_TMP=$(mktemp "$STATE/.containers.XXXXXX") || return 1
  printf '# containers=1\n' > "$CONTAINER_CATALOG_TMP"
}
container_catalog_skip() {
  # A damaged per-container record cannot hide every other system.
  if command -v log >/dev/null; then log "catalog: skipping container $1 ($2)"; fi
  return 0
}
container_catalog_add() {
  # The first six columns retain the legacy image row. New fields follow.
  [ "${CONTAINER_CATALOG_BUSY:-0}" != 1 ] || return 1
  local id name location original optimized ready generation record path transport descriptor place status private_bytes content portmaster share_retroarch
  id=$1; name=$2; location=$3; original=$4; optimized=$5; ready=$6
  generation=$7; record=$8; path=$9; transport=${10}
  if command -v container_is_removed >/dev/null && container_is_removed "$id" "$generation"; then return 0; fi
  # Orphaned legacy conversions can describe the same family more than once.
  # Match the resolver's first valid candidate and publish one container row.
  if awk -F '\t' -v id="$id" '$1==id {found=1} END {exit !found}' "$CONTAINER_CATALOG_TMP"; then return 0; fi
  [ ! -f "$CONTROL/removals/$id/ready" ] || { container_catalog_skip "$id" removal_pending; return 0; }
  if [ -e "$CONTROL/containers/$id.conf" ] || [ -L "$CONTROL/containers/$id.conf" ]; then
    local existing
    existing=$(container_descriptor "$id") || { container_catalog_skip "$id" descriptor_invalid; return 0; }
    [ "$(field "$existing" bg_removed)" != 1 ] || return 0
  fi
  container_write_descriptor "$id" "$generation" "$record" "$name" "$transport" "$path" || {
    [ "$?" != 3 ] || CONTAINER_CATALOG_BUSY=1
    container_catalog_skip "$id" descriptor_unavailable; return 0
  }
  descriptor=$CONTAINER_DESCRIPTOR
  if [ "$transport" = partition ]; then place=partition
  else case "$location" in /mnt/media_rw/*|/storage/*) place=games ;; *) place=internal ;; esac; fi
  status=$(container_running_state "$id")
  local usable=1
  if ! container_usable "$id" "$generation"; then usable=0; status=error; fi
  content=$(container_content_path "$id" "$generation") || return 1
  portmaster=0
  if container_content_ready "$id" "$generation" &&
     { [ -f "$content/roms/tools/PortMaster.sh" ] || [ -f "$content/roms/tools/PortMaster/PortMaster.sh" ]; }; then portmaster=1; fi
  container_configure "$id" portmaster "$portmaster" || {
    [ "$?" != 3 ] || CONTAINER_CATALOG_BUSY=1
    return 1
  }
  private_bytes=$(cat "$content/size.bytes" 2>/dev/null) || private_bytes=0
  case "$private_bytes" in ''|*[!0-9]*) private_bytes=0 ;; esac
  share_retroarch=$(field "$descriptor" retroarch_sync)
  [ "$share_retroarch" = 1 ] || share_retroarch=0
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t0\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$id" "$name" "$location" "$original" "$optimized" "$ready" \
    "$(field "$descriptor" system)" "$(field "$descriptor" version)" "$(field "$descriptor" kind)" "$place" "$status" \
    "$(field "$descriptor" name_hex)" "$private_bytes" "$(field "$descriptor" boot)" "$(field "$descriptor" memory_mb)" \
    "$(field "$descriptor" cpu_percent)" "$(hex_name "$path")" "$generation" "$transport" "$portmaster" "$(field "$descriptor" revision)" "$(field "$descriptor" origin)" "$share_retroarch" "$usable" >> "$CONTAINER_CATALOG_TMP"

}
container_catalog_finish() {
  # A writer backed off for an import. Keep the last complete snapshot.
  if [ "${CONTAINER_CATALOG_BUSY:-0}" = 1 ]; then
    rm -f "$CONTAINER_CATALOG_TMP"
    return 1
  fi
  local selected default id flag temporary
  if command -v background_catalog_append >/dev/null; then background_catalog_append || return 1; fi
  selected=$(getprop "$SELECT_PROP")
  default=$(awk -F '\t' -v selected="$selected" '
    /^[#]/ {next}
    $1==selected && $9=="fullscreen" && $25!=0 {chosen=$1}
    $9!="fullscreen" || $25==0 {next}
    $7=="arkos" || $7=="arkos4clone" || $7=="mustardos" {next}
    {
      priority=($7=="darkos"?5:$7=="darkosre"?4:$7=="darkos4clone"?3.5:$7=="darkosen"?3:$9=="fullscreen"?2:1)
      version=$8;rank=substr(version,5,4) substr(version,1,2) substr(version,3,2)
      if(priority>best || (priority==best && "x" rank>"x" latest)){best=priority;latest=rank;fallback=$1}
    }
    END {if(selected!="")print chosen;else print fallback}
  ' "$CONTAINER_CATALOG_TMP") || return 1
  temporary=$(mktemp "$STATE/.containers.XXXXXX") || return 1
  if ! awk -F '\t' -v OFS='\t' -v selected="$default" '/^[#]/ {print;next} {$12=($1==selected?1:0);print}' "$CONTAINER_CATALOG_TMP" > "$temporary"; then
    rm -f "$temporary"; return 1
  fi
  while read -r id; do
    valid_id "$id" || continue
    flag=0; [ "$id" != "$default" ] || flag=1
    container_configure "$id" default "$flag" || { rm -f "$temporary"; return 1; }
  done <<EOF_CONTAINER_IDS
$(awk -F '\t' '!/^[#]/ {print $1}' "$CONTAINER_CATALOG_TMP")
EOF_CONTAINER_IDS
  chmod 0644 "$temporary" && mv -f "$temporary" "$STATE/containers.tsv" || { rm -f "$temporary"; return 1; }
  rm -f "$CONTAINER_CATALOG_TMP"
  CONTAINER_CATALOG_TMP=
}
container_content_ready() {
  local content
  content=$(container_content_path "$1" "$2") || return 1
  [ -d "$content/roms" ] && [ ! -L "$content" ] &&
    [ "$(cat "$content/generation" 2>/dev/null)" = "$2" ] && [ -f "$content/manifest.tsv" ]
}
container_unpack_payload() {
  # The worker's bind exists only in its private mount namespace.
  "$SUPPORT" namespace /system/bin/sh "$0" container-seed-worker "$ROOT" "$1"
}
container_seed_worker() {
  ROOT=$1
  local stage target rc=0
  stage=$2; target="$ROOT/run/.andr36oid-content-stage"
  [ "${A36_OPT_PRIVATE:-0}" = 1 ] && [ -d "$stage" ] && [ ! -L "$stage" ] || return 1
  mkdir -p "$target" || return 1
  mount -o bind "$stage" "$target" || return 1
  A36_LOOP_JOURNAL="$stage/.seed-loops" "$GUEST" "$ROOT" generic quiet -- /bin/sh -c '
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    export PATH
    umask 022
    /usr/bin/tar --same-owner --same-permissions -xf /roms.tar -C /run/.andr36oid-content-stage || exit 1
    if [ -d /tempthemes ]; then
      rm -rf /run/.andr36oid-content-stage/roms/themes || exit 1
      mkdir -p /run/.andr36oid-content-stage/roms/themes || exit 1
      cp -a /tempthemes/. /run/.andr36oid-content-stage/roms/themes/ || exit 1
    fi
  ' || rc=$?
  umount "$target" || return 1
  return "$rc"
}
prepare_container_content() {
  valid_id "${FAMILY:-}" && valid_id "${GENERATION:-}" || return 1
  local content base themes estimate available required stage allocated stage_device stage_inode directory
  [ -f "$ROOT/roms.tar" ] || { CONTAINER_CONTENT=; return 0; }
  content=$(container_content_path "$FAMILY" "$GENERATION") || return 1
  container_content_ready "$FAMILY" "$GENERATION" && { "$SUPPORT" content-filesystem "$content" >/dev/null || return 1; CONTAINER_CONTENT=$content; return 0; }
  [ ! -e "$content" ] && [ ! -L "$content" ] || { log 'The private system content is incomplete.'; return 1; }
  base=${content%/*}
  mkdir -p "$base" || return 1
  [ "$(readlink -f "$base")" = "$base" ] || return 1
  themes=$(root_path "$ROOT" /tempthemes) || return 1
  [ -d "$themes" ] || themes=-
  estimate=$("$SUPPORT" content-estimate "$ROOT/roms.tar" "$themes" "$base") || { log 'Cannot prepare private system content on this filesystem.'; return 1; }
  available=$(field "$estimate" available); required=$(field "$estimate" required)
  bytes_ge "$available" "$required" || { log "Not enough space for private system content: $required bytes needed."; return 1; }
  stage=$(mktemp -d "$base/.content-stage.XXXXXX") || return 1
  stage_device=$(stat -c %d "$stage") && stage_inode=$(stat -c %i "$stage") || { rm -rf "$stage"; return 1; }
  if ! container_unpack_payload "$stage"; then rm -rf "$stage"; return 1; fi
  # Absence is meaningful: an empty private music/tools directory must never
  # fall through to another system's files on the shared card.
  for directory in bgmusic themes tools launchimages shutdownimages backup; do
    mkdir -p "$stage/roms/$directory" && chmod 0755 "$stage/roms/$directory" || { rm -rf "$stage"; return 1; }
  done
  chmod 0755 "$stage/roms" || { rm -rf "$stage"; return 1; }
  if ! "$SUPPORT" content-index "$stage/roms" > "$stage/manifest.tsv"; then
    rm -rf "$stage"; return 1
  fi
  printf '%s\n' "$GENERATION" > "$stage/generation" || { rm -rf "$stage"; return 1; }
  printf '%s\n' "$estimate" > "$stage/space.txt" || { rm -rf "$stage"; return 1; }
  allocated=$(du -sk "$stage" | awk '{printf "%.0f",$1*1024}') || { rm -rf "$stage"; return 1; }
  printf '%s\n' "$allocated" > "$stage/size.bytes" || { rm -rf "$stage"; return 1; }
  chmod 0755 "$stage" || { rm -rf "$stage"; return 1; }
  "$SUPPORT" fsync "$stage/manifest.tsv" && "$SUPPORT" fsync "$stage/generation" && \
    "$SUPPORT" fsync "$stage/space.txt" && "$SUPPORT" fsync "$stage/size.bytes" && "$SUPPORT" fsync "$stage" || { rm -rf "$stage"; return 1; }
  if ! "$SUPPORT" content-publish "$stage" "$content" "$stage_device" "$stage_inode"; then rm -rf "$stage"; return 1; fi
  CONTAINER_CONTENT=$content
  log "Private system content is ready: $allocated bytes."
}

container_inventory_path() {
  valid_id "$1" && valid_id "$2" || return 1
  printf '%s/content-inventories/%s-%s.tsv\n' "$CONTROL" "$1" "$2"
}
container_inventory_ready() {
  local inventory header
  inventory=$(container_inventory_path "$1" "$2") || return 1
  [ -f "$inventory" ] && [ ! -L "$inventory" ] || return 1
  IFS= read -r header < "$inventory" || return 1
  [ "$header" = "# container=$1 generation=$2 assets=2" ]
}
container_inventory_cleanup() {
  # This worker uses a private namespace and its own persistent loop journal.
  [ "${A36_OPT_PRIVATE:-0}" = 1 ] || return 1
  case "$STATE" in "$CONTROL/content-inventories/".stage.*) ;; *) return 1 ;; esac
  if mounted_at "$LOWER"; then umount "$LOWER" || return 1; fi
  release_session_loop || return 1
  rm -rf -- "$STATE"
}
# Btrfs rejects another loop for a mounted filesystem ID. Only borrow
# this session's read-only lower, never the overlay or another generation.
container_inventory_btrfs() {
  local probe loop uuid
  [ "$(cat "$CONTROL/mounted-image")" = "$FAMILY:$GENERATION:$ACTIVE_ID" ] || return 1
  loop=$(awk -v path="$LOWER" '$2==path && $3=="btrfs" && ("," $4 ",") ~ /,ro,/ {print $1}' /proc/mounts)
  case "$loop" in /dev/block/loop[0-9]*|/dev/loop[0-9]*) ;; *) return 1 ;; esac
  probe=$("$SUPPORT" probe "$EFFECTIVE") || return 1
  [ "$(field "$probe" format)" = btrfs ] && [ "$(field "$probe" generation)" = "$GENERATION" ] || return 1
  uuid=$(field "$probe" fs_uuid | sed 's/^\(.\{8\}\)\(.\{4\}\)\(.\{4\}\)\(.\{4\}\)\(.\{12\}\)$/\1-\2-\3-\4-\5/')
  [ "${#uuid}" = 36 ] && [ -e "/sys/fs/btrfs/$uuid/devices/${loop##*/}" ] || return 1
  "$SUPPORT" loop-owned "$loop" "$(field "$probe" device)" "$(field "$probe" inode)" "$(field "$probe" offset)"
}
container_inventory_worker() {
  [ "${A36_OPT_PRIVATE:-0}" = 1 ] && valid_id "$1" && valid_id "$2" || return 2
  local id expected inventory stage tar_path borrowed=
  id=$1; expected=$2
  inventory=$(container_inventory_path "$id" "$expected") || return 1
  container_inventory_ready "$id" "$expected" && return 0
  resolve_selected_image "$id" && [ "$FAMILY" = "$id" ] && [ "$GENERATION" = "$expected" ] || return 1
  if [ "${SOURCE_TRANSPORT:-file}" = file ] && [ "$EFFECTIVE_FORMAT" = btrfs ] &&
     [ "$EFFECTIVE" = "$SOURCE" ] && mounted_at "$LOWER" &&
     [ "$(cut -d: -f1 "$CONTROL/mounted-image" 2>/dev/null)" = "$id" ]; then
    container_inventory_btrfs || return 1
    borrowed=$LOWER
  fi
  mkdir -p "$CONTROL/content-inventories" && chmod 0700 "$CONTROL/content-inventories" || return 1
  [ "$(readlink -f "$CONTROL/content-inventories")" = "$CONTROL/content-inventories" ] || return 1
  stage=$(mktemp -d "$CONTROL/content-inventories/.stage.XXXXXX") || return 1
  STATE=$stage; LOG="$STATE/worker.log"; LOWER="$STATE/lower"; LOOPDEV=; BOUND=
  trap 'container_inventory_cleanup' EXIT
  trap 'exit 143' TERM HUP INT
  mkdir "$LOWER" || return 1
  printf '%s\n%s\n%s\n' "$(boot_id)" "$$" "$(process_start $$)" > "$STATE/owner" || return 1
  if [ -n "$borrowed" ]; then
    # The worker owns just this bind in its private namespace. Its loop
    # journal stays empty, so normal cleanup cannot detach the session loop.
    mount -o bind "$borrowed" "$LOWER" || return 1
  else
    attach_lower "$EFFECTIVE" "$EFFECTIVE_FORMAT" content-inventory || return 1
  fi
  printf '# container=%s generation=%s assets=2\n' "$id" "$expected" > "$STATE/inventory" || return 1
  tar_path=$(root_path "$LOWER" /roms.tar) || return 1
  if [ -f "$tar_path" ]; then "$SUPPORT" content-tar-index "$tar_path" >> "$STATE/inventory" || return 1; fi
  if [ -d "$LOWER/tempthemes" ]; then
    "$SUPPORT" content-source-index "$LOWER/tempthemes" > "$STATE/theme-index" || return 1
    awk -F '\t' 'BEGIN{OFS="\t"} NF==4 {$2="7468656d65732f" $2; print}' "$STATE/theme-index" >> "$STATE/inventory" || return 1
  fi
  umount "$LOWER" && forget_mount "$LOWER" && release_session_loop || return 1
  chmod 0600 "$STATE/inventory" && "$SUPPORT" fsync "$STATE/inventory" &&
    mv -f "$STATE/inventory" "$inventory" && "$SUPPORT" fsync "$CONTROL/content-inventories" || return 1
  container_inventory_cleanup || return 1
  trap - EXIT HUP INT TERM
}
container_inventory_recover() (
  local stage stamp pid start
  for stage in "$CONTROL/content-inventories/".stage.*; do
    [ -d "$stage" ] && [ ! -L "$stage" ] || continue
    stamp=; pid=; start=
    { IFS= read -r stamp; IFS= read -r pid; IFS= read -r start; } < "$stage/owner" 2>/dev/null || :
    if [ "$stamp" = "$(boot_id)" ]; then
      case "$pid:$start" in *[!0-9:]*|:*|*:) ;; *)
        if [ "$(process_start "$pid")" = "$start" ]; then return 1; fi ;;
      esac
      # The old mount namespace died with its worker. Retire only the journaled
      # inode/offset association; never detach a loop by its bare device name.
      STATE=$stage; LOOPDEV=
      release_session_loop || return 1
    fi
    rm -rf -- "$stage" || return 1
  done
)
container_prepare_inventories() {
  local id generation
  container_inventory_recover || return 1
  while IFS="$(printf '\t')" read -r id generation; do
    valid_id "$id" && valid_id "$generation" || continue
    container_inventory_ready "$id" "$generation" && continue
    "$SUPPORT" namespace /system/bin/sh "$0" container-inventory-worker "$id" "$generation" || return 1
    container_inventory_ready "$id" "$generation" || return 1
  done <<EOF_CONTAINER_INVENTORIES
$(awk -F '\t' '!/^[#]/ && NF>=20 && $9=="fullscreen" {print $1 "\t" $19}' "$STATE/containers.tsv")
EOF_CONTAINER_INVENTORIES
}

container_edit_request() {
  local token file id action value extra record
  token=$1
  [ "${#token}" = 32 ] && case "$token" in *[!0-9a-f]*) false ;; *) true ;; esac || return 2
  file="${A36_CONTAINER_REQUESTS:-/data/user/0/org.andr36oid.subsystemsetup/files}/container-$token.request"
  [ -f "$file" ] && [ ! -L "$file" ] && [ "$(stat -c %s "$file")" -le 2048 ] || return 2
  id=; action=; value=; extra=
  if ! { IFS= read -r id && IFS= read -r action && IFS= read -r value && ! IFS= read -r extra; } < "$file"; then
    rm -f "$file"; return 2
  fi
  rm -f "$file"
  valid_id "$id" && [ -z "$extra" ] || return 2
  if [ "$action" = remove ] && command -v container_remove >/dev/null; then
    record=$(container_descriptor "$id") || return 1
    if [ "$(field "$record" kind)" = fullscreen ]; then
      [ -z "$value" ] || return 2
      acquire_waiting configure || return 1
      trap 'release_operation' EXIT
      container_remove "$id" || { release_operation; trap - EXIT; return 1; }
      publish select_error ""; operation_done done
      release_operation; trap - EXIT
      scan_images || : # it is removed already
      return 0
    fi
  fi
  case "$action" in name_hex|kind|boot|memory_mb|cpu_percent|retroarch_sync|import|remove|background_start|background_stop|background_remove|bg_start|bg_stop|bg_remove|bg_network|bg_init|bg_cpu_shares|bg_pids|bg_stop_seconds) ;; *) return 2 ;; esac
  case "$action" in background_start) action=bg_start;; background_stop) action=bg_stop;; background_remove) action=bg_remove;; esac
  if [ "$action" = import ]; then
    local bg_import_rc=0
    # The select service has no stdout/stderr, so keep the refusal ("unknown root
    # format", "not enough space ...") where the problem report and logcat see it.
    background_import "$id" "$value" 2>"$STATE/container-import.log" || bg_import_rc=$?
    if [ "$bg_import_rc" != 0 ]; then
      log "container import failed: rc=$bg_import_rc $(tail -n 3 "$STATE/container-import.log" 2>/dev/null | tr '\n' ' ')"
      /system/bin/log -p w -t andr36oid-subsystem "container import failed: rc=$bg_import_rc $(tail -n 1 "$STATE/container-import.log" 2>/dev/null)" 2>/dev/null || :
    fi
    publish bg_error "$bg_import_rc"; publish bg_done_token "$token"
    if [ "$bg_import_rc" = 0 ] && [ "$(prop session)" != running ]; then scan_images || :; fi
    return 0
  fi
  record=$(container_descriptor "$id") || return 1
  if [ "$action" = remove ] && [ "$(field "$record" kind)" = background ]; then action=bg_remove; fi
  if [ "$(field "$record" kind)" = background ] && [ "$action" != kind ]; then
    local bg_rc=0
    background_edit "$id" "$action" "$value" || bg_rc=$?
    publish bg_error "$bg_rc"
    publish bg_done_token "$token"
    if [ "$bg_rc" = 0 ] && [ "$(prop session)" != running ]; then scan_images || :; fi
    # Token-scoped failure must not complete/fail another fullscreen operation.
    return 0
  fi
  case "$action" in bg_*) return 2;; esac
  acquire_waiting configure || return 1
  trap 'release_operation' EXIT
  record=$(container_descriptor "$id") || return 1
  if [ "$action" = kind ]; then
    [ "$(container_running_state "$id")" = stopped ] || return 1
    [ "$value" != background ] || [ "$(field "$record" default)" != 1 ] || return 1
  fi
  container_configure "$id" "$action" "$value" || return 1
  publish select_error ""
  operation_done done
  release_operation; trap - EXIT
  scan_images || : # the change is stored already
}

container_bind_assets() {
  local directory target
  [ -n "${CONTAINER_CONTENT:-}" ] || return 0
  for directory in bgmusic themes tools launchimages shutdownimages backup; do
    target=$(root_path "$ROOT" "/roms/$directory") || return 1
    mkdir -p "$target" || return 1
    bind_mount "$CONTAINER_CONTENT/roms/$directory" "$target" || return 1
    remount_exec "$target" || return 1
  done
}
# bind_mount journals before it binds; a bind that failed must not stay there.
container_bind_theme() {
  bind_mount "$1" "$2" && return 0
  mounted_at "$2" || forget_mount "$2"
  return 1
}
# DavMP3 lists its shipped themes and the user's own in /roms/music/themes.
# Show both for the session without copying DavOS files to the card (only an
# empty themes folder is created there, once DavMP3 has made /roms/music).
# The view is a tmpfs: a theme folder created inside it during the session is
# not kept (copy own themes to the card's music/themes instead).
# overlayfs refuses the case-insensitive card as a layer, so the folder gets a
# view in /run with each theme bound in: the card's own first, then shipped
# ones it lacks.
container_bind_music_themes() {
  local shipped themes view entry name lower names card
  [ -n "${CONTAINER_CONTENT:-}" ] && davos_rootfs || return 0
  shipped="$CONTAINER_CONTENT/roms/music/themes"
  [ -d "$shipped" ] && [ ! -L "$shipped" ] && [ -d "$ROOT/roms" ] || return 0
  # DavMP3 creates /roms/music on its first start; until then leave the card be.
  [ -d "$ROOT/roms/music" ] && [ ! -L "$ROOT/roms/music" ] && [ ! -L "$ROOT/roms/music/themes" ] || return 0
  view="$ROOT/run/andr36oid-music-themes"
  if [ -z "${ROMS_SOURCE:-}" ] || [ ! "$ROOT/roms" -ef "$ROMS_SOURCE" ] || [ -e "$view" ] ||
     ! mkdir -p "$ROOT/roms/music/themes" 2>/dev/null; then
    log 'music themes: card folder unavailable; shipped DavMP3 themes not shown'; return 0
  fi
  # A case-insensitive card keeps the spelling that was looked up first, which
  # may be neither ours nor the stored one. Ask the kernel: the mount table will
  # say the same, and the journal must match it for a warm start and an unstage.
  themes=$(readlink /proc/self/fd/0 < "$ROOT/roms/music/themes") || themes=
  case "$themes" in "$ROOT"/roms/*) ;; *) log 'music themes: folder path unknown; shipped DavMP3 themes not shown'; return 0 ;; esac
  mounted_at "$themes" && return 0
  card="$ROMS_SOURCE/${themes#"$ROOT"/roms/}"
  mkdir "$view" || return 0
  names=
  for entry in "$themes"/*; do
    [ -d "$entry" ] && [ ! -L "$entry" ] || continue
    name=${entry##*/}
    mkdir "$view/$name" || return 0
    names="$names/$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')/"
  done
  container_bind_theme "$view" "$themes" || { log 'music themes: could not prepare the themes view'; return 0; }
  for entry in "$view"/*; do
    [ -d "$entry" ] || continue
    name=${entry##*/}
    container_bind_theme "$card/$name" "$themes/$name" || log "music themes: could not show the card's $name"
  done
  for entry in "$shipped"/*; do
    [ -d "$entry" ] && [ ! -L "$entry" ] || continue
    name=${entry##*/}
    lower=$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')
    case "$names" in *"/$lower/"*) continue ;; esac
    mkdir "$view/$name" && container_bind_theme "$entry" "$themes/$name" || log "music themes: could not show $name"
  done
  log 'music themes: shipped DavMP3 themes shown beside the card'"'"'s own'
  return 0
}
# The user's own tools: <card>/subsystem/<system>/tools, on any card or on internal
# storage. Every entry becomes a link in the private Tools folder, as card ports do
# in the ports view, so scripts find it under /opt/system/Tools, a tool can edit or
# delete its entry without touching the card, and new files stay private. The card's
# general /tools folder belongs to another system and stays hidden. Runs at every
# session start, so files added to a parked stage show too. The folder is never
# created here. The dArkOS family's images are in subsystem/darkosen, so its tools
# may be there too, and any other folder that holds the started image counts as well.
container_tools_folders() {
  local folder= source="${SOURCE:-${IMAGE:-}}"
  printf '%s\n' "$1"
  case "$1" in darkosen) ;; darkos*) echo darkosen ;; esac
  case "$source" in */subsystem/*/*) folder=${source%/*}; folder=${folder##*/} ;; esac
  case "$folder" in ''|"$1"|darkosen) ;; *) printf '%s\n' "$folder" ;; esac
}
container_tools_cards() {
  local source guest dir seen='|' media=${A36_MEDIA_RW:-/mnt/media_rw} internal=${A36_INTERNAL_MEDIA:-/data/media/0}
  local folder folders; folders=$(container_tools_folders "$1"); set --
  # The games storage of this session first, in the order of its rules.
  while IFS="$(printf '\t')" read -r source guest; do
    case "$source" in
      "$media"/*) dir=${source#"$media"/}; set -- "$@" "$media/${dir%%/*}" ;;
      "$DIRECT_CARD_BASE"/*) dir=${source#"$DIRECT_CARD_BASE"/}; set -- "$@" "$DIRECT_CARD_BASE/${dir%%/*}" ;;
    esac
  done < "$STATE/roms-map"
  for dir in "$@" "$media"/* "$internal"; do
    case "$seen" in *"|$dir|"*) continue ;; esac
    seen="$seen$dir|"
    [ -d "$dir/subsystem" ] && [ ! -L "$dir/subsystem" ] || continue
    while IFS= read -r folder; do
      [ -d "$dir/subsystem/$folder/tools" ] || continue
      [ -L "$dir/subsystem/$folder" ] || [ -L "$dir/subsystem/$folder/tools" ] || printf '%s\n' "$dir/subsystem/$folder/tools"
    done <<EOF_TOOLS_FOLDERS
$folders
EOF_TOOLS_FOLDERS
  done
}
container_card_tools() {
  [ -n "${CONTAINER_CONTENT:-}" ] && [ -s "$STATE/roms-map" ] || return 0
  local tools="$CONTAINER_CONTENT/roms/tools" system card dir base source guest entry name n=0 count scripts found
  local newline='
'
  [ -d "$tools" ] && [ ! -L "$tools" ] || return 0
  # Links of the last session: the card or the folder may be gone.
  # One readlink for all: a target ends in the name of its link.
  set --
  for entry in "$tools"/*; do
    [ -L "$entry" ] || continue
    case "$entry" in
      *"$newline"*) case "$(readlink "$entry")" in /*/subsystem/*/tools/*|/run/andr36oid-system-tools/*) rm -f "$entry" ;; esac ;;
      *) set -- "$@" "$entry" ;;
    esac
  done
  if [ "$#" != 0 ]; then
    dir=$(readlink "$@"); set --
    while IFS= read -r entry; do
      case "$entry" in
        /*/subsystem/*/tools/*|/run/andr36oid-system-tools/*) [ ! -L "$tools/${entry##*/}" ] || set -- "$@" "$tools/${entry##*/}" ;;
      esac
    done <<EOF_TOOLS_LINKS
$dir
EOF_TOOLS_LINKS
    [ "$#" = 0 ] || rm -f "$@"
  fi
  # Usually nobody has such a folder: stop before any process is started.
  found=0
  for dir in "${A36_MEDIA_RW:-/mnt/media_rw}"/*/subsystem/*/tools "$DIRECT_CARD_BASE"/*/subsystem/*/tools \
      "${A36_INTERNAL_MEDIA:-/data/media/0}"/subsystem/*/tools; do [ ! -d "$dir" ] || found=1; done
  [ "$found" = 1 ] || return 0
  system=$(field "${CONTAINER_DESCRIPTOR:-}" system)
  [ -n "$system" ] || system=$(field "$(container_descriptor "${FAMILY:-}")" system)
  container_valid_system "$system" && [ "$system" != mustardos ] || return 0
  while IFS= read -r dir; do
    [ -n "$dir" ] || continue
    card=${dir%/subsystem/*}; base=
    # A card that is already in the session needs no mount of its own.
    while IFS="$(printf '\t')" read -r source guest; do
      [ -z "$base" ] && [ "$source" = "$card" ] &&
        [ "$ROOT$guest${dir#"$card"}" -ef "$dir" ] && base="$guest${dir#"$card"}"
    done < "$STATE/roms-map"
    if [ -z "$base" ]; then
      n=$((n+1)); base="/run/andr36oid-system-tools/$n"
      # An earlier ES start of this session wrote its mounts from a subshell.
      BOUND=$(cat "$STATE/session.mounts") || return 0
      # A folder that was replaced while the stage was parked is mounted again.
      if [ ! "$ROOT$base" -ef "$dir" ] && mounted_at "$ROOT$base"; then
        umount "$ROOT$base" && forget_mount "$ROOT$base" || { log "tools: old folder still in use, $dir not shown"; continue; }
      fi
      if [ ! "$ROOT$base" -ef "$dir" ]; then
        mkdir -p "$ROOT$base" && container_bind_theme "$dir" "$ROOT$base" && remount_exec "$ROOT$base" ||
          { log "tools: could not show $dir"; continue; }
      fi
    fi
    # Links and modes in one go: every process counts at a session start.
    set --; count=0; scripts=0
    for entry in "$dir"/*; do
      [ -e "$entry" ] && [ ! -L "$entry" ] || continue
      name=${entry##*/}
      # PortMaster belongs to each system; its private launcher is adapted.
      case "$name" in [Pp][Oo][Rr][Tt][Mm][Aa][Ss][Tt][Ee][Rr]|[Pp][Oo][Rr][Tt][Mm][Aa][Ss][Tt][Ee][Rr].[Ss][Hh]) continue ;; esac
      if [ -e "$tools/$name" ] || [ -L "$tools/$name" ]; then
        log "tools: $name is already in the Tools menu; the one in $dir is not shown"; continue
      fi
      case "$name" in *.sh|*.SH) [ -x "$entry" ] || scripts=1 ;; esac
      set -- "$@" "$base/$name"; count=$((count+1))
    done
    [ "$count" = 0 ] || ln -s "$@" "$tools/" || log "tools: could not add every file of $dir"
    # Internal storage has real modes, and copied files are not executable there.
    [ "$scripts" = 0 ] || chmod a+rx "$dir"/*.[Ss][Hh] 2>/dev/null
    log "tools: $count from $dir in the Tools menu"
  done <<EOF_TOOLS_CARDS
$(container_tools_cards "$system")
EOF_TOOLS_CARDS
  return 0
}
container_refresh_content() {
  phase content-refresh "$DIRECT_HELPER" content-prepare "$CONTAINER_CONTENT" "$ROMS_SOURCE" "$CONTROL" "$FAMILY" "$GENERATION" "$ROOT/roms.tar" >>"$LOG" 2>&1
}
provision_container() {
  valid_id "$FAMILY" && valid_id "$GENERATION" || return 1
  # Only this image's row may learn "DavOS" from its mounted rootfs.
  CONTAINER_ROOTFS_DAVOS_ID=; CONTAINER_ROOTFS_OTHER_ID=
  if [ "${SOURCE_TRANSPORT:-file}" = file ]; then
    if container_rootfs_davos; then CONTAINER_ROOTFS_DAVOS_ID="$FAMILY:$GENERATION"
    else CONTAINER_ROOTFS_OTHER_ID="$FAMILY:$GENERATION"; fi
  fi
  phase content-descriptor container_write_descriptor "$FAMILY" "$GENERATION" "$RECORD" "${SOURCE##*/}" "${SOURCE_TRANSPORT:-file}" "$SOURCE" || return 1
  # A fresh scan/install publishes the catalog. Do not enumerate every root
  # twice during a selected-root launch: those scans used to take over a minute.
  # Refresh only if this generation has not been catalogued yet. Run in a
  # subshell so other cards cannot replace the launch's resolver globals.
  if ! awk -F '\t' -v id="$FAMILY" -v generation="$GENERATION" \
      '$1==id && $19==generation {found=1} END {exit !found}' "$STATE/containers.tsv" 2>/dev/null; then
    ( CONTAINER_ROOTFS_DAVOS_ID=; CONTAINER_ROOTFS_OTHER_ID=; write_catalog ) || return 1
  fi
  setprop sys.andr36oid.subsystem.provisioning 1 || return 1
  log 'Preparing private files for this container...'
  phase prepare_container_content prepare_container_content || return 1
  phase container_prepare_inventories container_prepare_inventories || return 1
  phase container_legacy_owner container_legacy_owner || return 1
  if [ -n "${CONTAINER_CONTENT:-}" ]; then
    container_refresh_content || return 1
    phase container_bind_mixed container_bind_mixed || return 1
    # Card port links point into /run. Resolve them before display handoff,
    # including a stage parked before its first guest session.
    phase container_bind_runtime container_bind_runtime || return 1
  fi
  phase container_bind_assets container_bind_assets || return 1
  phase container_bind_music_themes container_bind_music_themes
  # Native PortMaster detection is selected-root work, independent of the app's
  # full catalog refresh. Update the small descriptor now; the next scan renders
  # it with current running/size fields.
  local portmaster=0
  if [ -n "${CONTAINER_CONTENT:-}" ] &&
     { [ -f "$CONTAINER_CONTENT/roms/tools/PortMaster.sh" ] || [ -f "$CONTAINER_CONTENT/roms/tools/PortMaster/PortMaster.sh" ]; }; then portmaster=1; fi
  [ "$(field "$CONTAINER_DESCRIPTOR" portmaster)" = "$portmaster" ] ||
    phase content-configure container_configure "$FAMILY" portmaster "$portmaster" || return 1
  setprop sys.andr36oid.subsystem.provisioning "" || return 1
}

# Installing another system never changes an existing default. Updating a file
# retains its local basename, and therefore its already-selected family id.
container_select_installed() {
  local current
  valid_id "$1" || return 1
  current=$(getprop "$SELECT_PROP")
  [ -z "$current" ] || return 0
  # Old installs can have a catalog default before the preference was ever
  # written. Pin that existing choice before the new catalog is ranked.
  current=$(container_default_id) || current=
  if [ -n "$current" ]; then setprop "$SELECT_PROP" "$current" || return 1
  else
    case "${2:-}" in arkos|arkos4clone|mustardos) return 0;; esac
    setprop "$SELECT_PROP" "$1" || return 1
  fi
  return 0
}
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

# The caller can own storage while an import owns catalog and needs storage.
# Allow short edits to finish, then yield to the import. Do not retry per row.
container_lock_catalog() {
  local retries=5
  until flock -n 8 8>&8; do
    [ "$retries" -gt 0 ] || return 3
    retries=$((retries - 1))
    sleep 0.1
  done
}

container_write_descriptor() {
  local result lock_home
  lock_home=${BG_HOME:-$CONTROL/background-runtime}
  if [ "${BG_CATALOG_LOCKED:-0}" = 1 ]; then container_write_descriptor_unlocked "$@"; return $?; fi
  result=$(
    mkdir -p "$lock_home" || exit 1
    exec 8>"$lock_home/catalog.lock"; container_lock_catalog || exit 3
    BG_CATALOG_LOCKED=1
    container_write_descriptor_unlocked "$@" || exit $?
    printf '%s\n' "$CONTAINER_DESCRIPTOR"
  ) || return $?
  CONTAINER_DESCRIPTOR=$result
}
container_configure() {
  if [ "${BG_CATALOG_LOCKED:-0}" = 1 ]; then container_configure_unlocked "$@"; return $?; fi
  (
    local lock_home
    lock_home=${BG_HOME:-$CONTROL/background-runtime}
    mkdir -p "$lock_home" || exit 1
    exec 8>"$lock_home/catalog.lock"; container_lock_catalog || exit 3
    BG_CATALOG_LOCKED=1
    container_configure_unlocked "$@"
  )
}

container_catalog_add_cached() {
  # The first six columns retain the legacy image row. New fields follow.
  local id name location original optimized ready generation record path transport descriptor place status private_bytes content portmaster share_retroarch
  id=$1; name=$2; location=$3; original=$4; optimized=$5; ready=$6
  generation=$7; record=$8; path=$9; transport=${10}
  if command -v container_is_removed >/dev/null && container_is_removed "$id" "$generation"; then return 0; fi
  # Orphaned legacy conversions can describe the same family more than once.
  # Match the resolver's first valid candidate and publish one container row.
  if awk -F '\t' -v id="$id" '$1==id {found=1} END {exit !found}' "$CONTAINER_CATALOG_TMP"; then return 0; fi
  [ ! -f "$CONTROL/removals/$id/ready" ] || { container_catalog_skip "$id" removal_pending; return 0; }
  if [ -e "$CONTROL/containers/$id.conf" ] || [ -L "$CONTROL/containers/$id.conf" ]; then
    local existing
    existing=$(container_descriptor "$id") || { container_catalog_skip "$id" descriptor_invalid; return 0; }
    [ "$(field "$existing" bg_removed)" != 1 ] || return 0
  fi
  descriptor=$(container_descriptor "$id") || { container_catalog_skip "$id" descriptor_invalid; return 0; }
  if [ "$transport" = partition ]; then place=partition
  else case "$location" in /mnt/media_rw/*|/storage/*) place=games ;; *) place=internal ;; esac; fi
  status=$(container_running_state "$id")
  content=$(container_content_path "$id" "$generation") || return 1
  portmaster=0
  if container_content_ready "$id" "$generation" &&
     { [ -f "$content/roms/tools/PortMaster.sh" ] || [ -f "$content/roms/tools/PortMaster/PortMaster.sh" ]; }; then portmaster=1; fi
  : # Cached display rows never mutate canonical descriptor metadata.
  private_bytes=$(cat "$content/size.bytes" 2>/dev/null) || private_bytes=0
  case "$private_bytes" in ''|*[!0-9]*) private_bytes=0 ;; esac
  share_retroarch=$(field "$descriptor" retroarch_sync)
  [ "$share_retroarch" = 1 ] || share_retroarch=0
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t0\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$id" "$name" "$location" "$original" "$optimized" "$ready" \
    "$(field "$descriptor" system)" "$(field "$descriptor" version)" "$(field "$descriptor" kind)" "$place" "$status" \
    "$(field "$descriptor" name_hex)" "$private_bytes" "$(field "$descriptor" boot)" "$(field "$descriptor" memory_mb)" \
    "$(field "$descriptor" cpu_percent)" "$(hex_name "$path")" "$generation" "$transport" "$portmaster" "$(field "$descriptor" revision)" "$(field "$descriptor" origin)" "$share_retroarch" >> "$CONTAINER_CATALOG_TMP"
}

container_legacy_owner() {
  [ ! -e "$CONTROL/legacy-content-owner" ] || return 0
  local chosen descriptor stamp found=0
  chosen=$(getprop "$SELECT_PROP")
  descriptor=$(container_descriptor "$chosen") || return 0
  [ "$(field "$descriptor" system)" = darkosen ] || return 0
  # Legacy dArkOSen merged into this card before container content existed.
  # A new system or a temporary start never acquires these old extras.
  for stamp in "$ROMS_SOURCE"/.andr36oid-darkosen-*.done; do [ ! -f "$stamp" ] || found=1; done
  [ "$found" = 1 ] || return 0
  printf '%s\n' "$chosen" > "$CONTROL/legacy-content-owner.tmp" &&
    chmod 0600 "$CONTROL/legacy-content-owner.tmp" &&
    mv "$CONTROL/legacy-content-owner.tmp" "$CONTROL/legacy-content-owner"
}
container_bind_mixed() {
  local path
  # This is the session's /roms clone, never the original public card mount.
  "$GUEST" --private-mount "$ROOT/roms" || return 1
  mkdir -p "$ROOT/run/andr36oid-content" "$ROOT/run/andr36oid-shared-roms" "$ROOT/roms/.andr36oid-system" "$ROOT/roms/.andr36oid-shared" "$ROOT/roms/ports" || return 1
  bind_mount "$ROMS_SOURCE" "$ROOT/roms/.andr36oid-shared" || return 1
  remount_exec "$ROOT/roms/.andr36oid-shared" || return 1
  bind_mount "$CONTAINER_CONTENT/menu-view" "$ROOT/roms/.andr36oid-system" || return 1
  for path in alg wolf scummvm pico-8/carts; do
    mkdir -p "$ROOT/roms/$path" || return 1
    bind_mount "$CONTAINER_CONTENT/menu-view/$path" "$ROOT/roms/$path" || return 1
    remount_exec "$ROOT/roms/$path" || return 1
  done
  bind_mount "$CONTAINER_CONTENT/ports-view" "$ROOT/roms/ports" || return 1
  remount_exec "$ROOT/roms/ports" || return 1
}

container_reuse_runtime() {
  local content
  content=$(container_content_path "$FAMILY" "$GENERATION") || return 1
  # The journal mount check already ran. Reject older stages without runtime
  # mounts and require the sources selected for this launch.
  grep -Fxq "$ROOT/run/andr36oid-content" "$STATE/session.mounts" &&
    grep -Fxq "$ROOT/run/andr36oid-shared-roms" "$STATE/session.mounts" &&
    [ "$ROOT/run/andr36oid-content" -ef "$content" ] &&
    [ "$ROOT/run/andr36oid-shared-roms" -ef "$ROMS_SOURCE" ] &&
    [ "$ROOT/roms/ports" -ef "$content/ports-view" ] &&
    [ -x "$ROOT/run/andr36oid-content-helper" ] || return 1
  CONTAINER_CONTENT=$content
}

container_bind_runtime() {
  [ -n "${CONTAINER_CONTENT:-}" ] || return 0
  # /run is the core phase's fresh tmpfs, so these mounts survive until exec.
  mkdir -p "$ROOT/run/andr36oid-content" "$ROOT/run/andr36oid-shared-roms" || return 1
  bind_mount "$CONTAINER_CONTENT" "$ROOT/run/andr36oid-content" || return 1
  bind_mount "$ROMS_SOURCE" "$ROOT/run/andr36oid-shared-roms" || return 1
  remount_exec "$ROOT/run/andr36oid-shared-roms" || return 1
  cp "$DIRECT_HELPER" "$ROOT/run/andr36oid-content-helper" && chmod 0755 "$ROOT/run/andr36oid-content-helper" || return 1
 }

# Theme catalog and a single bounded materialization for Yasaburō. Only source
# roots already selected by the broker are passed to the asset helper.
es_themes_sources() {
  local operation=$1 output=$2 token=$3 lower=$4 upper=$5 content=$6 layer root homes home name part
  shift 6
  for layer in lower upper; do
    case "$layer" in lower) root=$lower ;; upper) root=$upper ;; esac
    [ -d "$root" ] && [ ! -L "$root" ] || continue
    part=$(root_path "$root" /etc/emulationstation/themes) || continue
    [ ! -d "$part" ] || set -- "$@" "$layer-etc" "$part"
    homes=$(root_path "$root" /home) || continue
    for home in "$homes"/*; do
      [ -d "$home" ] && [ ! -L "$home" ] || continue
      name=${home##*/}
      case "$name" in ''|*[!0-9A-Za-z._-]*) continue ;; esac
      [ "${#name}" -le 40 ] || continue
      part=$(root_path "$root" "/home/$name/.emulationstation/themes") || continue
      [ ! -d "$part" ] || set -- "$@" "$layer-$name" "$part"
    done
    part=$(root_path "$root" /root/.emulationstation/themes) || continue
    [ ! -d "$part" ] || set -- "$@" "$layer-root" "$part"
  done
  if [ -d "$content" ] && [ ! -L "$content" ]; then
    # Native private /roms/themes is ES's system theme directory for dArkOS.
    set -- "content" "$content" "$@"
  fi
  case "$operation" in
    scan) "$DIRECT_HELPER" estheme-index "$@" > "$output" ;;
    extract) "$DIRECT_HELPER" estheme-extract "$output" "$token" "$@" ;;
    *) return 2 ;;
  esac
}

es_themes_cleanup() {
  [ "${A36_OPT_PRIVATE:-0}" = 1 ] || return 1
  case "$STATE" in "$CONTROL/estheme-workers/".stage.*) ;; *) return 1 ;; esac
  if mounted_at "$LOWER"; then umount "$LOWER" || return 1; fi
  release_session_loop || return 1
  rm -f -- "$STATE/session.mounts" "$STATE/owner"
  rmdir "$LOWER" "$STATE"
}

es_themes_worker() {
  [ "${A36_OPT_PRIVATE:-0}" = 1 ] && valid_id "$2" && valid_id "$3" || return 2
  local operation=$1 id=$2 generation=$3 token=$4 public index stage source_base shared picked current
  public="$STATE/esthemes"
  index="$public/$id/$generation"
  source_base="$STATE/images/$id/$generation/native1"
  shared="$source_base/content/roms/themes"
  case "$operation" in scan|extract) ;; *) return 2 ;; esac
  resolve_selected_image "$id" && [ "$FAMILY" = "$id" ] && [ "$GENERATION" = "$generation" ] || return 1
  mkdir -p "$CONTROL/estheme-workers" "$index" "$public/cache" || return 1
  [ "$(readlink -f "$public")" = "$public" ] && [ "$(readlink -f "$index")" = "$index" ] &&
    [ "$(readlink -f "$public/cache")" = "$public/cache" ] &&
    [ "$(readlink -f "$CONTROL/estheme-workers")" = "$CONTROL/estheme-workers" ] || return 1
  chmod 0700 "$CONTROL/estheme-workers" || return 1
  chmod 0755 "$public" "$public/$id" "$index" "$public/cache" || return 1
  while IFS= read -r picked; do
    # Stale stages are touched only after retiring their recorded backing identity.
    if [ -d "$picked" ] && [ ! -L "$picked" ]; then
      ( STATE=$picked; LOWER="$STATE/lower"; es_themes_cleanup ) || return 1
    fi
  done <<EOF_ES_STAGES
$(find "$CONTROL/estheme-workers" -mindepth 1 -maxdepth 1 -type d -name '.stage.*')
EOF_ES_STAGES
  stage=$(mktemp -d "$CONTROL/estheme-workers/.stage.XXXXXX") || return 1
  STATE=$stage; LOWER="$stage/lower"; LOOPDEV=; BOUND=
  trap 'es_themes_cleanup' EXIT
  trap 'exit 143' TERM HUP INT
  mkdir "$LOWER" || return 1
  attach_lower "$EFFECTIVE" "$EFFECTIVE_FORMAT" theme-inspect || return 1
  current="$id-$generation-$token"
  if [ "$operation" = scan ]; then
    es_themes_sources scan "$index/index.tmp" "" "$LOWER" "$source_base/upper" "$shared" || return 1
    chmod 0644 "$index/index.tmp" && mv -f "$index/index.tmp" "$index/index.tsv" || return 1
  else
    if [ -d "$public/cache/$current" ]; then
      "$DIRECT_HELPER" estheme-prune "$public/cache" "$current"
      return $?
    fi
    "$DIRECT_HELPER" estheme-prune "$public/cache" "" || return 1
    picked=$(mktemp -d "$public/cache/.pending.XXXXXX") || return 1
    if ! es_themes_sources extract "$picked" "$token" "$LOWER" "$source_base/upper" "$shared" ||
       ! chmod 0755 "$picked" || ! mv -T "$picked" "$public/cache/$current"; then
      "$DIRECT_HELPER" estheme-prune "$public/cache" "" || :
      return 1
    fi
    "$DIRECT_HELPER" estheme-prune "$public/cache" "$current" || return 1
  fi
  es_themes_cleanup || return 1
  trap - EXIT HUP INT TERM
}

es_themes_request() {
  local request id token generation path catalog="$STATE/containers.tsv" result
  request=$(getprop sys.andr36oid.esthemes.request)
  [ -n "$request" ] || request=scan
  [ "$(prop session)" != running ] && [ "$(getprop sys.boot_completed)" = 1 ] || return 1
  setprop sys.andr36oid.esthemes.request "" || return 1
  result=0
  if [ "$request" = scan ] || [ "$request" = rescan ]; then
    while IFS="$(printf '\t')" read -r id generation; do
      valid_id "$id" && valid_id "$generation" || continue
      path="$STATE/esthemes/$id/$generation/index.tsv"
      [ "$request" = rescan ] || [ ! -f "$path" ] || continue
      acquire_operation scan || return 1
      "$SUPPORT" namespace /system/bin/sh "$0" esthemes-worker scan "$id" "$generation" "" || result=1
      release_operation
    done <<EOF_ES_CATALOG
$(awk -F '\t' '!/^[#]/ && $9=="fullscreen" && $6==1 && $7 ~ /^(darkos|darkosre|darkosen|davos|arkos|arkos4clone|darkos4clone)$/ {print $1 "\t" $19}' "$catalog")
EOF_ES_CATALOG
  else
    id=${request%:*}; token=${request##*:}
    valid_id "$id" && [ "${#token}" = 16 ] || return 2
    case "$token" in *[!0-9a-f]*) return 2 ;; esac
    generation=$(awk -F '\t' -v id="$id" '$1==id && $9=="fullscreen" && $6==1 {print $19;exit}' "$catalog")
    valid_id "$generation" || return 1
    [ -f "$STATE/esthemes/$id/$generation/index.tsv" ] || return 1
    acquire_operation scan || return 1
    "$SUPPORT" namespace /system/bin/sh "$0" esthemes-worker extract "$id" "$generation" "$token" || result=1
    release_operation
  fi
  return "$result"
}
