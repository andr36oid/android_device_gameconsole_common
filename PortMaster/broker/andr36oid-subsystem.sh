#!/system/bin/sh
# SPDX-License-Identifier: MIT
# andr36oid Subsystem for Linux - handoff broker.
#
# Boots the user's dArkOS (dArkOSen) userspace - EmulationStation / PortMaster and
# its ports - on the console's real GPU, by handing the display off from Android
# for the duration and restoring Android cleanly on exit. Nothing of dArkOS is
# shipped with andr36oid: the rootfs comes from a dArkOSen image the user supplies.
#
# Proven mechanics (see work/reports/portmaster, gates G1-G3 + the ES bring-up):
#   * Android `stop` tears down zygote/system_server and SurfaceFlinger but leaves
#     the HWC composer; stopping the composer AFTER SF has exited frees /dev/dri/
#     card0 without the 4.19 drm_fb_release flush_work wedge. With no system_server
#     there is no DisplayManager re-asserting the mode and no PowerManager to
#     suspend-freeze a clone.
#   * The freed card0 + /dev/mali0 drive dArkOS's libmali (bifrost-g31 r13p0, the
#     exact pairing for our kbase UK 11.29) via SDL2 KMSDRM. Confirmed on hardware.
#   * Extraction/mounting must leave the ELF loader (ld-linux-aarch64.so.1)
#     executable or the kernel cannot exec any dynamic binary (EACCES on PT_INTERP).
#
# Layering of the "return" path:
#   a port exits  -> back to EmulationStation (its own quit / gptokeyb chord)
#   ES "Quit"     -> back to Android (ES is our main process; its exit restores)
#   force chord / guardian -> back to Android even if ES hangs.
#
# Usage (root):
#   andr36oid-subsystem.sh start           # mount (if needed), handoff, run ES
#   andr36oid-subsystem.sh run <port.sh>   # handoff, run a single port, restore
#   andr36oid-subsystem.sh stop            # force teardown + restore Android

set -u
# Hundreds of small tools run in here. Those in this folder need no shared
# libraries: each one starts in 5 instead of 29 ms. Their upper and lower case
# only knows A to Z.
[ ! -d /system/bin/andr36oid-tools ] || PATH=/system/bin/andr36oid-tools:$PATH
# Only explicit UI scans may reuse a complete catalog snapshot. Native code
# checks storage/operation locks, source metadata and the completed boot choice.
# Mount/start callers still run the full resolver and admission checks below.
case "${1:-}" in scan|scan-prop)
  if [ -z "${A36_IMAGE:-}" ] && [ -z "${A36_ONCE_ID:-}" ] &&
     [ -d /dev/__properties__ ] && [ -x /system/bin/andr36oid-direct ] &&
     timeout -k 1 2 /system/bin/andr36oid-direct catalog-cache check >/dev/null 2>&1; then exit 0; fi ;;
esac
# A disappearing live-log reader must not abort restoration or leave the
# lifetime/storage locks held. A caught handler resets to default on exec, so
# guest programs retain normal SIGPIPE behavior.
trap ':' PIPE
IFS=' ' read -r BROKER_ENTER_UPTIME BROKER_IDLE_SECONDS < /proc/uptime
umask 022

# --- configuration -----------------------------------------------------------
STATE=${A36_STATE:-/data/local/tmp/portmaster}
export A36_LOOP_JOURNAL="$STATE/session.guest-loops"
ROOT=${A36_ROOT:-/data/local/tmp/darkfull}   # dArkOS rootfs mountpoint (or dir)
IMAGE=${A36_IMAGE:-}                          # optional rootfs/disk image
HANDOFF=${A36_HANDOFF:-1}
KEYHELD=${A36_KEYHELD:-/system/bin/andr36oid-keyheld}
CHROOT=${A36_CHROOT:-/system/bin/chroot}
HWC=${A36_HWC:-vendor.hwcomposer-2-1}
GUARD_GRACE=${A36_GUARD_GRACE:-20}
# How a full "start" brings up the dArkOS frontend: systemd (B1, boot dArkOS's own
# init in a PID namespace - full session state), wrapper (run ES's wrapper directly,
# the proven 60fps path), or bare (the raw ES binary, legacy).
# Default to wrapper: the systemd path is not ready yet, and when it fails to boot it
# leaves DRM master/mode held by the killed /sbin/init, so the wrapper fallback (and
# even the Android restore afterwards) then floods "Could not queue pageflip: -22" and
# the display wedges. The wrapper path takes clean DRM and is the verified 60fps bring-up.
# Set A36_SESSION_MODE=systemd to work on the B1 container path.
SESSION_MODE=${A36_SESSION_MODE:-wrapper}
FB=${A36_FB:-/dev/graphics/fb0}               # fbdev node for the handoff splash
SPLASH=${A36_SPLASH:-/system/etc/andr36oid-splash.raw}
[ -f "$SPLASH" ] || SPLASH=/data/local/tmp/andr36oid-splash.raw   # test fallback
# where the user drops the image, searched in order (first existing wins)
IMAGE_SEARCH="/storage/*/subsystem/darkosen/*.img /mnt/media_rw/*/subsystem/darkosen/*.img /data/subsystem/darkosen/*.img /mnt/media_rw/*/subsystem/*/*.img"

mkdir -p "$STATE"
LOG="$STATE/subsystem.log"
log() {
  local line seconds idle
  IFS=' ' read -r seconds idle < /proc/uptime
  line="${seconds%.*}s $*"
  if [ -n "${KSH_VERSION:-}" ]; then print -r -- "$line" >> "$LOG"
  else printf '%s\n' "$line" >> "$LOG"; fi
  if [ "${LIVE_LOG:-0}" = 1 ]; then
    if [ -n "${KSH_VERSION:-}" ]; then print -r -- "$line"
    else printf '%s\n' "$line"; fi
  fi
  return 0
}
[ "$(id -u)" = 0 ] || { echo "subsystem: must run as root" >&2; exit 1; }

# --- rootfs: supported filesystem image or MBR/GPT disk + writable overlay ----
# The lower stays read-only; each image has its own upper/work on /data. Never
# reuse one image's overlay for another. Keep the extracted-directory fallback
# for developer use, but an explicit IMAGE always takes precedence over it.
LOWER="$STATE/lower"; UPPER="$STATE/upper"; WORK="$STATE/work"; LOOPDEV=""
BOUND=""; DID_HANDOFF=0; SESSION_OWNED=0; SESSION_USER_EXIT=0
DIRECT_EXIT_POWER=
track_mount() {
  BOUND="$1
$BOUND"
  { if [ -n "${KSH_VERSION:-}" ]; then print -r -- "$BOUND"
    else printf '%s\n' "$BOUND"; fi; } > "$STATE/session.mounts.tmp" &&
    mv -f "$STATE/session.mounts.tmp" "$STATE/session.mounts"
}
forget_mount() {
  BOUND=$(printf '%s\n' "$BOUND" | awk -v p="$1" '$0!=p')
  printf '%s\n' "$BOUND" > "$STATE/session.mounts.tmp" &&
    mv -f "$STATE/session.mounts.tmp" "$STATE/session.mounts"
}
bind_mount() {
  # These card-derived targets have a single broker-owned layer. Journal
  # before bind, including the gap between the mount and a worker crash.
  case "$2" in
    "$ROOT"/roms)
      # Direct startup has just mounted a fresh guest root. No vold or
      # additional mount-table scan on the original single-card path.
      [ ! -L "$2" ] && track_mount "$2" && mount -o bind "$1" "$2" ;;
    "$ROOT"/roms[0-9]*|"$ROOT"/roms/*|"$ROOT"/opt/system/Tools|"$ROOT"/run/andr36oid-*)
      [ ! -L "$2" ] && ! mounted_at "$2" && track_mount "$2" && mount -o bind "$1" "$2" ;;
    *) mount -o bind "$1" "$2" && track_mount "$2" ;;
  esac
}

# The lines of a mount journal that are still in the mount table, in order.
still_mounted_paths() {
  awk 'FILENAME==ARGV[1] {paths[++n]=$0;next}
    {gsub(/\\040/," ",$2);gsub(/\\011/,"\t",$2);mounted[$2]=1}
    END{for(i=1;i<=n;i++)if(mounted[paths[i]])print paths[i]}' "$1" /proc/mounts
}

release_recorded_session_mounts() {
  [ -f "$STATE/session.mounts" ] || return 0
  if [ -f "$STATE/roms-plan.json" ]; then
    "$DIRECT_HELPER" mounts owned "$ROOT" "$STATE" || { log "storage: refusing unowned mount"; return 1; }
  fi
  local b remaining rc=0 mode=${1:-} left=$STATE/session.mounts
  # Keep the original journal until the whole batch has been reconciled. A
  # crash merely leaves already-detached paths for the next recovery to ignore.
  if [ "$mode" != strict ]; then
    # One umount for the whole journal, newest first: a process per path took
    # 1.6 s of every return on the R36XX. Only what is still mounted afterwards
    # goes through the loop. An eviction (strict) stops at the first busy path.
    set --
    while IFS= read -r b; do [ -z "$b" ] || set -- "$@" "$b"; done < "$STATE/session.mounts"
    if [ "$#" -gt 1 ]; then
      umount "$@" 2>/dev/null || :
      left=$(mktemp "$STATE/.left-mounts.XXXXXX") || return 1
      if ! still_mounted_paths "$STATE/session.mounts" > "$left"; then
        rm -f "$left"; left=$STATE/session.mounts
      fi
    fi
  fi
  while IFS= read -r b; do
    [ -n "$b" ] || continue
    if ! umount "$b" 2>/dev/null; then
      # Scan only on failure, not once after every successful syscall. Preserve
      # stacked journal entries: each row removes one layer in newest-first order.
      if awk -v p="$b" '{gsub(/\\040/," ",$2);gsub(/\\011/,"\t",$2)} $2==p {f=1} END{exit !f}' /proc/mounts; then
        # Shutdown eviction must not detach a busy card behind vold.
        if [ "$mode" = strict ]; then log "prestage: busy mount $b"; rc=1; break; fi
        if umount -l "$b" 2>/dev/null; then
          [ "${A36_DIRECT_BOOT:-0}" != 1 ] || direct_dirty session_mount_busy
        else rc=1; log "mount still busy: $b"; fi
      fi
    fi
  done < "$left"
  [ "$left" = "$STATE/session.mounts" ] || rm -f "$left"
  # One mount-table read and one atomic journal rewrite, rather than two shell
  # processes and a full mount-table scan per detached path.
  remaining=$(mktemp "$STATE/.remaining-mounts.XXXXXX") || return 1
  if ! still_mounted_paths "$STATE/session.mounts" > "$remaining" ||
     ! mv -f "$remaining" "$STATE/session.mounts"; then
    rm -f "$remaining"; return 1
  fi
  BOUND=$(cat "$STATE/session.mounts") || return 1
  [ ! -s "$STATE/session.mounts" ] || rc=1
  return "$rc"
}


# True if the top mount at a path carries noexec in /proc/mounts. Mount points
# here are space-free under $ROOT, so a plain field match is safe; the last
# matching line wins (the topmost mount after a remount,exec,bind).
mount_is_noexec() {
  "${GUEST:-/system/bin/andr36oid-guest}" --is-noexec "$1"
}
# Wait (at most $1 seconds) until Android has mounted the games card that
# andr36oid-easyroms resolved. Returns at once when there is no such card.
wait_games_card_mount() {
  local id n=0
  id=$(getprop sys.andr36oid.easyroms.id)
  [ -n "$id" ] || return 0
  while [ "$n" -lt "$1" ]; do
    # Not line by line in the shell, which takes half a second and more for the whole table.
    ! grep -q "^/dev/block/vold/$id /mnt/media_rw/" /proc/mounts || return 0
    sleep 1; n=$((n+1))
  done
  return 1
}
# Drop noexec from one bind mount. toybox 0.8.3 fails this bind remount with
# EINVAL on the 5.10 kernel (it worked on 4.19), so fall back to the guest
# helper, which issues the plain MS_BIND|MS_REMOUNT syscall.
remount_exec() {
  # The native helper checks this mount's flags directly; no scan of the
  # thousands of temporary hotfix mounts and no redundant remount syscall.
  "${GUEST:-/system/bin/andr36oid-guest}" --remount-exec "$1"
}
detect_image() {
  [ -n "$IMAGE" ] && return 0
  local g
  for g in $IMAGE_SEARCH; do [ -f "$g" ] && { IMAGE="$g"; return 0; }; done
  return 1
}
# Resolve symlinks as the chroot would, including absolute /sbin/init links and
# usr-merged directories. Host-side test -f alone follows absolute links outside
# the image and can incorrectly accept a dangling init or miss a valid target.
root_path() {
  local base="$1" todo="${2#/}" resolved="" component link hops=0
  while [ -n "$todo" ]; do
    component=${todo%%/*}
    if [ "$todo" = "$component" ]; then todo=""; else todo=${todo#*/}; fi
    case "$component" in ''|.) continue ;; ..) resolved=${resolved%/*}; continue ;; esac
    if [ -L "$base$resolved/$component" ]; then
      hops=$((hops+1)); [ "$hops" -le 40 ] || return 1
      link=$(readlink "$base$resolved/$component") || return 1
      case "$link" in /*) resolved="" ;; esac
      todo="${link#/}${todo:+/$todo}"
    else
      resolved="$resolved/$component"
    fi
  done
  printf '%s\n' "$base$resolved"
}
root_file() {
  local path
  path=$(root_path "$1" "$2") || return 1
  [ -f "$path" ]
}
has_init() {
  local p
  for p in /sbin/init /init /bin/init /usr/lib/systemd/systemd /lib/systemd/systemd; do
    if root_file "$1" "$p"; then INIT="$p"; return 0; fi
  done
  return 1
}
find_es() {
  local p
  for p in /usr/bin/emulationstation/emulationstation.sh /usr/bin/emulationstation/emulationstation /usr/bin/emulationstation /usr/bin/EmulationStation; do
    if root_file "$1" "$p"; then ES="$p"; return 0; fi
  done
  return 1
}
eligible_rootfs() {
  local p
  has_init "$1" && return 0
  find_es "$1" && return 0
  for p in /roms/tools/PortMaster.sh /roms/tools/PortMaster/PortMaster.sh /usr/bin/portmaster "$arg" "$arg.sh"; do
    [ -n "$p" ] && root_file "$1" "$p" && return 0
  done
  # A chosen port can live on the Android games card, bound later at /roms.
  if [ "$cmd" = run ] && [ -e "$1/bin/sh" ]; then
    for p in /mnt/media_rw/*; do
      case "$arg" in /roms/*)
        [ -f "$p/${arg#/roms/}" ] || [ -f "$p/${arg#/roms/}.sh" ] || continue
        return 0 ;;
      esac
    done
  fi
  return 1
}
# Record before attachment; no recovery path may detach a bare device name.
record_session_loop() {
  case "$1:$2:$3" in *[!0-9:]*|:*|*::*|*:) return 1 ;; esac
  printf '%s %s %s %s\n' "$LOOPDEV" "$1" "$2" "$3" > "$STATE/session.loop.tmp" &&
    mv -f "$STATE/session.loop.tmp" "$STATE/session.loop"
}
release_session_loop() {
  local loop dev ino offset extra
  [ -s "$STATE/session.loop" ] || { LOOPDEV=; return 0; }
  read -r loop dev ino offset extra < "$STATE/session.loop" || return 1
  case "$loop" in /dev/loop[0-9]*|/dev/block/loop[0-9]*) ;; *) return 1 ;; esac
  case "$dev:$ino:$offset" in *[!0-9:]*|:*|*::*|*:) log "legacy/invalid loop identity; refusing detach"; return 1 ;; esac
  [ -z "$extra" ] || return 1
  # The helper checks identity and detaches through the same open loop FD.
  # Already-detached and recycled associations are safe to forget; I/O errors
  # retain the journal. Never fall back to losetup -d on a bare name.
  "$SUPPORT" retire-owned "$loop" "$dev" "$ino" "$offset" || return 1
  rm -f "$STATE/session.loop" || return 1
  LOOPDEV=
}
mount_generic_rootfs() {
  if [ -z "$IMAGE" ] && eligible_rootfs "$ROOT"; then
    setprop sys.andr36oid.subsystem.boot_pending "" 2>/dev/null
    log "rootfs present at $ROOT"; return 0
  fi
  # vold may expose EASYROMS after boot_completed. The key was sampled already;
  # wait here, without resampling it or changing the boot decision.
  local tries=0 offsets off fs identity
  while ! detect_image; do
    [ "$(getprop sys.andr36oid.subsystem.boot_pending)" = 1 ] && [ "$tries" -lt 60 ] || break
    sleep 1; tries=$((tries+1))
  done
  setprop sys.andr36oid.subsystem.boot_pending "" 2>/dev/null
  [ -f "$IMAGE" ] || { log "no rootfs image found (default search: $IMAGE_SEARCH)"; return 1; }
  log "using image $IMAGE"
  # Key on stable file identity (inode/size/mtime), NOT the mount's device number:
  # the games card and the overlay get a fresh st_dev on every boot/remount, so a %d
  # in the key changed every launch and re-ran the whole (~8 min) dArkOSen setup.
  identity=$(printf '%s\n%s\n' "$IMAGE" "$(stat -c '%i:%s:%Y' "$IMAGE")" | cksum | awk '{print $1}')
  IMAGE_ID="$identity"
  UPPER="$STATE/images/$identity/upper"; WORK="$STATE/images/$identity/work"
  mkdir -p "$LOWER" "$UPPER" "$WORK" "$ROOT"
  offsets="0 $(partition_offsets "$IMAGE")"
  for off in $offsets; do
    fs=$(image_fstype "$IMAGE" "$off")
    [ -n "$fs" ] || continue
    LOOPDEV=$(losetup -f) || return 1
    record_session_loop "$(stat -c %d "$IMAGE")" "$(stat -c %i "$IMAGE")" "$off" || return 1
    # No -S: this device's toybox truncates large sizelimits to 32 bits.
    if loop_attach_ro "$LOOPDEV" "$IMAGE" "$off"; then
      local loop_check dev_check ino_check off_check
      read -r loop_check dev_check ino_check off_check < "$STATE/session.loop" || return 1
      "$SUPPORT" loop-owned "$LOOPDEV" "$dev_check" "$ino_check" "$off_check" || return 1
      if mount -t "$fs" -o ro "$LOOPDEV" "$LOWER"; then
        track_mount "$LOWER" || return 1
        if eligible_rootfs "$LOWER"; then
          mount -t overlay overlay -o "lowerdir=$LOWER,upperdir=$UPPER,workdir=$WORK" "$ROOT" || return 1
          track_mount "$ROOT" || return 1; MOUNTED=1
          log "mounted eligible $fs rootfs at byte $off (ro + overlay) at $ROOT"
          return 0
        fi
        umount "$LOWER" || return 1
        forget_mount "$LOWER"
      fi
    fi
    release_session_loop || return 1
  done
  log "image has no mountable btrfs/ext4/squashfs/erofs rootfs with init or a launch target"
  return 1
}
# Partition fields are little-endian (this console is aarch64 LE).
_le32() { dd if="$1" bs=1 skip="$2" count=4 2>/dev/null | od -An -tu4 | tr -d ' '; }
_type8() { dd if="$1" bs=1 skip="$2" count=1 2>/dev/null | od -An -tu1 | tr -d ' '; }

# Probe magic directly: Android's toybox blkid does not recognize erofs. Offsets
# are byte offsets; raw filesystems and all eligible MBR/GPT partitions are tried.
_hex() { dd if="$1" bs=1 skip="$2" count="$3" 2>/dev/null | od -An -tx1 | tr -d ' \n'; }
_le64() { dd if="$1" bs=1 skip="$2" count=8 2>/dev/null | od -An -tu8 | tr -d ' \n'; }
image_fstype() {
  local image="$1" off="$2"
  case "$(_hex "$image" "$off" 4)" in 68737173) echo squashfs; return ;; esac
  case "$(_hex "$image" $((off+1024)) 4)" in e2e1f5e0) echo erofs; return ;; esac
  case "$(_hex "$image" $((off+1080)) 2)" in 53ef) echo ext4; return ;; esac
  case "$(_hex "$image" $((off+65600)) 8)" in 5f42485266535f4d) echo btrfs; return ;; esac
}
partition_offsets() {
  [ "$(_hex "$1" 510 2)" = 55aa ] || return 0
  local i base t start table count entsize
  if [ "$(_hex "$1" 512 8)" = 4546492050415254 ]; then
    table=$(_le64 "$1" 584); count=$(_le32 "$1" 592); entsize=$(_le32 "$1" 596)
    # Bound all reads, including on corrupt/user-supplied partition tables.
    [ "${table:-0}" -gt 1 ] && [ "${count:-0}" -gt 0 ] && [ "$count" -le 4096 ] &&
      [ "${entsize:-0}" -ge 128 ] && [ "$entsize" -le 4096 ] || return 0
    i=0
    while [ "$i" -lt "$count" ]; do
      base=$((table*512+i*entsize)); start=$(_le64 "$1" $((base+32)))
      [ "${start:-0}" -gt 0 ] && echo $((start*512))
      i=$((i+1))
    done
  else
    for i in 0 1 2 3; do
      base=$((446+i*16)); t=$(_type8 "$1" $((base+4)))
      [ "$t" = 131 ] || continue
      start=$(_le32 "$1" $((base+8)))
      [ "${start:-0}" -gt 0 ] && echo $((start*512))
    done
  fi
}

# --- exec-bit repair (only for a legacy extracted dir) --------------------------
# A real btrfs mount already has correct exec bits; chmod-ing over the overlay
# would copy EVERY binary up into the upper (slow, fills /data). So skip entirely
# when we mounted an image; only repair when running against an extracted dir.
fix_exec_bits() {
  [ "${MOUNTED:-0}" = 1 ] && { log "mounted image: exec bits are native, skipping repair"; return 0; }
  chmod 0755 "$ROOT"/usr/lib/aarch64-linux-gnu/ld-linux-aarch64.so.1 2>/dev/null
  [ -e "$ROOT/usr/lib/ld-linux-aarch64.so.1" ] || \
    ln -sf aarch64-linux-gnu/ld-linux-aarch64.so.1 "$ROOT/usr/lib/ld-linux-aarch64.so.1" 2>/dev/null
  for d in bin usr/bin sbin usr/sbin usr/local/bin opt; do
    [ -d "$ROOT/$d" ] && find "$ROOT/$d" -type f -exec chmod 0755 {} + 2>/dev/null
  done
}

# Global games storage settings. Only an opaque request token crosses init.
mount_api() {
  local token next pmn=/data/local/tmp/portmaster-native
  token=$(prop mounts_token)
  publish mounts_token ""
  [ "$(prop request)" != mounts ] || publish request ""
  case "$token" in *[!0-9a-f]*|"") return 2 ;; esac
  [ "${#token}" = 32 ] || return 2
  if ! acquire_operation mounts; then
    "$DIRECT_HELPER" mounts api "$token" busy
    return $?
  fi
  trap 'release_operation' EXIT
  if { [ -e "$pmn/lock" ] || [ -e "$pmn/session.active" ]; } &&
     { [ ! -s "$pmn/session.boot_id" ] || [ "$(cat "$pmn/session.boot_id")" = "$(boot_id)" ]; }; then
    "$DIRECT_HELPER" mounts api "$token" busy
    return $?
  fi
  next=$("$DIRECT_HELPER" mounts api "$token" check) || return 1
  [ -n "$next" ] || return 0
  # Only validated, non-empty changes reach eviction. Keep both locks
  # through the recheck of request, revision and live source identities.
  if [ -f "$STATE/prestage.ready" ] || [ -s "$STATE/session.mounts" ]; then
    prestage_unmount_locked || next=busy
  fi
  "$DIRECT_HELPER" mounts api "$token" "$next"
}

mount_storage() {
  local direct= problem
  if [ "${A36_DIRECT_BOOT:-0}" = 1 ] && [ ! -e "$CONTROL/mounts-v1.json" ]; then
    # Keep the no-rule startup on the original owned EASYROMS path.
    mkdir -p "$ROOT/roms" || return 1
    if [ -n "$(getprop sys.andr36oid.easyroms.id)" ]; then ROMS_SOURCE=$(direct_card_path) || return 1
    else ROMS_SOURCE=/data/media/0; [ -d "$ROMS_SOURCE" ] || return 1; fi
    bind_mount "$ROMS_SOURCE" "$ROOT/roms" && remount_exec "$ROOT/roms" || return 1
    printf '%s\t/roms\n' "$ROMS_SOURCE" > "$STATE/roms-map" || return 1
    log "storage: direct owned $ROMS_SOURCE -> /roms"
    return 0
  fi
  if [ "${A36_DIRECT_BOOT:-0}" = 1 ] && [ -n "$(getprop sys.andr36oid.easyroms.id)" ]; then
    direct=$(direct_card_path) || return 1
  fi
  if ! problem=$("$DIRECT_HELPER" mounts bind "$ROOT" "$STATE" "$direct" 2>>"$LOG"); then
    publish launch_error "${problem:-Games storage unavailable}"
    log "storage: ${problem:-mount resolution failed}"
    return 1
  fi
  BOUND=$(cat "$STATE/session.mounts") || return 1
  IFS="$(printf '\t')" read -r ROMS_SOURCE _guest < "$STATE/roms-map" || return 1
  [ "$_guest" = /roms ] && [ -n "$ROMS_SOURCE" ] || return 1
  if [ -e "$CONTROL/mounts-v1.json" ]; then
    local source target
    while IFS="$(printf '\t')" read -r source target; do
      [ "$target" = /roms2 ] || continue
      case "$source" in /data/media/0|/data/media/0/*|/mnt/andr36oid-direct/*)
        : > "$ROOT/run/andr36oid-fixed-sd2" || return 1 ;;
      esac
    done < "$STATE/roms-map"
  fi
  log "storage: $ROMS_SOURCE -> /roms"
  return 0
}

# The stamp is on the games volume, keyed by the rootfs/overlay identity. An
# interrupted or failed merge leaves no stamp; the next launch retries safely.
# Stage on the games filesystem as media_rw. Only completed files are renamed
# into place; a retry discards an incomplete staging tree before starting again.
# dArkOS/ArkOS surfaces the user tools (PortMaster, shader packs, theme tools) in
# EmulationStation's Tools menu by reading /opt/system/Tools, which upstream fills
# with a `/roms/tools -> /opt/system/Tools` bind from its live fstab. We launch ES
# without systemd and blank the guest fstab, so that bind never happens and the
# Tools menu - PortMaster included - comes up empty. Re-create it here, after the
# games card (and its merged tools/) is bound at /roms. Best effort: a tools menu
# that cannot be surfaced must never block the session.
mount_tools_menu() {
  # muOS has no ES Tools menu. Its own PortMaster lives on private storage.
  if command -v mustardos_rootfs >/dev/null && mustardos_rootfs; then
    mustardos_portmaster_tools || log "MustardOS: keeping existing Tools path"
    return 0
  fi
  [ -d "$ROOT/roms/tools" ] || return 0
  mkdir -p "$ROOT/opt/system/Tools" 2>/dev/null || return 0
  if bind_mount "$ROOT/roms/tools" "$ROOT/opt/system/Tools"; then
    remount_exec "$ROOT/opt/system/Tools" >/dev/null
    mount_is_noexec "$ROOT/opt/system/Tools" && log "warning: Tools menu is noexec; tools may not launch from ES"
    log "tools: /roms/tools -> /opt/system/Tools (PortMaster + tools in ES menu)"
  else
    log "could not surface /roms/tools in the Tools menu"
  fi
  return 0
}

write_roms_merge_script() {
  cat > "$ROOT/run/andr36oid-roms-merge" <<'ROMS_MERGE'
#!/bin/sh
set -eu
PATH=/usr/bin:/bin
export PATH
case "${1:-}" in ''|*[!0-9]*) exit 2 ;; esac
linux_stage=/var/tmp/.andr36oid-roms-stage-$1
card_stage=/roms/.andr36oid-darkosen-stage-$1
if [ "${2:-prepare}" = prepare ]; then
  [ -d /var/tmp ] && [ ! -L /var/tmp ] || exit 1
  available=$(df -Pk /var/tmp | awk 'NR==2 {print $4}')
  archive=$(stat -c %s /roms.tar)
  themes=0
  [ ! -d /tempthemes ] || themes=$(du -sk /tempthemes | awk '{print $1}')
  awk -v available="$available" -v archive="$archive" -v themes="$themes" \
    'BEGIN {exit !(available*1024 >= (archive+themes*1024)*2+67108864)}' || {
    echo 'Not enough space to prepare game folders.'
    exit 1
  }
  rm -rf -- "$linux_stage" "$card_stage"
  trap 'rm -rf -- "$linux_stage" "$card_stage"' EXIT HUP INT TERM
  umask 077
  mkdir -- "$linux_stage"
  # Read native files as root: some images ship themes unreadable by media_rw.
  /usr/bin/tar --no-same-owner --no-same-permissions --warning=no-timestamp \
    -xf /roms.tar -C "$linux_stage"
  [ -d "$linux_stage/roms" ] || exit 1
  if [ -d /tempthemes ]; then
    rm -rf -- "$linux_stage/roms/themes"
    mkdir -p -- "$linux_stage/roms/themes"
    cp -R --no-preserve=mode,ownership /tempthemes/. "$linux_stage/roms/themes/"
  fi
  if find "$linux_stage/roms" ! -type d ! -type f -print | grep .; then exit 1; fi
  # exFAT/sdcardfs cannot restore arbitrary native directory permissions.
  /usr/bin/tar -C "$linux_stage" --mode=a+rwX -cf "$linux_stage/.card.tar" roms
  chown -R 1023:1023 "$linux_stage"
  /usr/bin/setpriv --reuid=1023 --regid=1023 --clear-groups \
    /bin/sh "$0" "$1" merge
  exit $?
fi
[ "$2" = merge ] || exit 2
umask 002
mkdir -- "$card_stage"
/usr/bin/tar --no-same-owner --no-same-permissions --no-overwrite-dir \
  --warning=no-timestamp -xf "$linux_stage/.card.tar" -C "$card_stage"
find "$card_stage/roms" -type d -exec /bin/sh -c '
  stage=$1; shift
  for src do
    [ "$src" = "$stage/roms" ] && continue
    mkdir -p -- "/roms/${src#"$stage/roms"/}" || exit 1
  done
' sh "$card_stage" {} +
find "$card_stage/roms" -type f -exec /bin/sh -c '
  stage=$1; shift
  for src do
    dst=/roms/${src#"$stage/roms"/}
    /usr/bin/mv --update=none -T --no-copy -- "$src" "$dst" || exit 1
  done
' sh "$card_stage" {} +
rm -rf -- "$card_stage"
ROMS_MERGE
  chmod 0755 "$ROOT/run/andr36oid-roms-merge"
}

prepare_native_game_paths() {
  # Daijishou's PICO-8 platform scans pico-8 recursively. ES otherwise starts
  # at carts/, missing games placed directly in the shared platform folder.
  if [ -f "$ROOT/etc/emulationstation/es_systems.cfg" ] &&
      grep -q '<path>/roms/pico-8/carts/</path>' "$ROOT/etc/emulationstation/es_systems.cfg"; then
    cp -p "$ROOT/etc/emulationstation/es_systems.cfg" "$ROOT/etc/emulationstation/es_systems.cfg.a36" || return 1
    sed 's|<path>/roms/pico-8/carts/</path>|<path>/roms/pico-8/</path>|' \
      "$ROOT/etc/emulationstation/es_systems.cfg" > "$ROOT/etc/emulationstation/es_systems.cfg.a36" || return 1
    mv "$ROOT/etc/emulationstation/es_systems.cfg.a36" "$ROOT/etc/emulationstation/es_systems.cfg" || return 1
  fi
}

provision_darkos() {
  [ -f "$ROOT/roms.tar" ] || return 0
  prepare_native_game_paths || return 1
  if [ -z "$IMAGE" ] && command -v provision_container >/dev/null; then provision_container; return $?; fi
  local key stamp
  # The "already merged" stamp must track the dArkOSen RELEASE, not the image file.
  # IMAGE_ID is cksum(stat of the .img), but the .img lives on a FAT card whose
  # synthesised inode changes on every remount -- so the key, and the whole ~8 min
  # merge, re-ran every boot. It is also wrong across an "optimise to EROFS" pass:
  # that rewrites the .img bytes while leaving roms.tar byte-identical, which must NOT
  # re-trigger the merge. roms.tar is the release payload -- a new dArkOSen release
  # always ships a new one -- so key on its size plus a hash of its head: stable across
  # reboots and an EROFS conversion, changes on a release upgrade, and cheap (reads
  # 64 KiB, not the whole ~300 MB tar).
  key=$( { stat -c %s "$ROOT/roms.tar"; dd if="$ROOT/roms.tar" bs=64k count=1 2>/dev/null; } | cksum | awk '{print $1}')
  stamp="$ROOT/roms/.andr36oid-darkosen-$key.done"
  [ -f "$stamp" ] && return 0
  # Check the actual bind, not just the existence or permissions of its source.
  # The write probe also catches a read-only underlying filesystem and vold races.
  if ! awk -v p="$ROOT/roms" '
    {gsub(/\\040/, " ", $2); gsub(/\\011/, "\t", $2)}
    $2==p {n=split($4, opts, ","); for (i=1; i<=n; i++) if (opts[i]=="rw") rw=1}
    END {exit !rw}' /proc/mounts ||
    ! "$GUEST" "$ROOT" generic quiet -- /usr/bin/setpriv --reuid=1023 --regid=1023 --clear-groups /bin/sh -c '
      PATH=/usr/bin:/bin; export PATH
      umask 002
      probe=/roms/.andr36oid-write-probe-$$
      mkdir "$probe" || exit 1
      trap '\''rm -f "$probe/file"; rmdir "$probe"'\'' EXIT HUP INT TERM
      printf test > "$probe/file" || exit 1
      rm "$probe/file" && rmdir "$probe" || exit 1
      trap - EXIT HUP INT TERM
    '; then
    log "games storage $ROMS_SOURCE is not mounted rw or writable by media_rw; try again when it is ready"
    return 1
  fi
  setprop sys.andr36oid.subsystem.provisioning 1 2>/dev/null
  # Show the setup progress even when the launch did not come from the subsystem
  # settings screen (a bare launch, or a boot straight into the subsystem): bring
  # the progress UI to the front so a new user is not left on a blank screen.
  # Best effort - provisioning still runs without it.
  if [ "${SOURCE_TRANSPORT:-file}" != partition ] || [ "${cmd:-}" != setup ]; then
    /system/bin/am start -n org.andr36oid.subsystemsetup/.SubsystemSetupActivity \
      --activity-single-top </dev/null >/dev/null 2>&1 || true
  fi
  log "Setting up game folders from this system..."
  write_roms_merge_script || return 1
  "$GUEST" "$ROOT" generic quiet -- /bin/sh /run/andr36oid-roms-merge "$key" || { log "Game folder setup failed; it will be retried on the next launch"; return 1; }
  sync || { log "could not save game folder setup"; return 1; }
  (umask 002; : > "$stamp") || { log "cannot record game folder setup completion"; return 1; }
  sync || { rm -f "$stamp"; log "could not save game folder setup completion"; return 1; }
  log "Game folder setup is complete"
  setprop sys.andr36oid.subsystem.provisioning "" 2>/dev/null
}

session_uses_init() {
  [ "$cmd" = start ] || return 1
  [ "$SESSION_MODE" = systemd ] && return 0
  { [ "$HANDOFF" = 0 ] && has_init "$ROOT"; } && return 0
  ! find_es "$ROOT"
}

install_systemctl_shim() {
  local dst="$ROOT/usr/local/bin/systemctl"
  # An overlay can retain the shim from a previous wrapper session. Remove only
  # our generated client before booting init, so systemd gets its real client.
  if session_uses_init; then
    if [ -f "$dst" ] && grep -q '^# andr36oid subsystem systemctl shim' "$dst"; then
      rm -f "$dst"
    fi
    return 0
  fi
  mkdir -p "$ROOT/usr/local/bin" || return 1
  cat > "$dst" <<'SHIM' || return 1
#!/bin/sh
# andr36oid subsystem systemctl shim (written by the broker).
# Also delegate if a retained copy is reached after switching session managers.
if [ "$(cat /run/.a36-session-manager 2>/dev/null)" = systemd ] ||
   [ "$(cat /proc/1/comm 2>/dev/null)" = systemd ]; then
  for client in /usr/bin/systemctl /bin/systemctl; do
    [ -x "$client" ] && [ ! "$client" -ef "$0" ] && exec "$client" "$@"
  done
  echo 'systemctl: real systemd client unavailable' >&2
  exit 1
fi

# Rotate only the original arguments; retained positional arguments stay separate
# at the end. Options may precede or follow the verb and may have operands.
verb=; options=1; remaining=$#; quiet=0
while [ "$remaining" -gt 0 ]; do
  a=$1; shift; remaining=$((remaining-1))
  if [ "$options" = 1 ]; then
    case "$a" in
      --) options=0; continue ;;
      --job-mode|--type|-t)
        [ "$remaining" -gt 0 ] || { echo "systemctl: missing operand for $a" >&2; exit 2; }
        value=$1; shift; remaining=$((remaining-1))
        case "$a:$value" in --job-mode:replace|--type:service|-t:service) continue ;; esac
        echo "systemctl: unsupported $a $value" >&2; exit 2 ;;
      --job-mode=replace|--type=service|--no-block|--no-pager|--no-ask-password|--full|-l|--plain) continue ;;
      --quiet|-q) quiet=1; continue ;;
      -*) echo "systemctl: unsupported option $a" >&2; exit 2 ;;
    esac
  fi
  if [ -z "$verb" ]; then verb=$a; else set -- "$@" "$a"; fi
done

# Match argv[0], including its boundary: the 16-character comm name is truncated
# by Linux, and an unanchored -f would also match the wrapper or a broker shell.
# /proc may be shared with Android; filter every candidate by its actual root.
unit_pids() {
  case "$1" in
    emulationstation) pattern='^(/usr/bin/emulationstation/emulationstation|/usr/bin/emulationstation|/usr/bin/EmulationStation)([[:space:]]|$)' ;;
    ogage) pattern='^/usr/local/bin/ogage([[:space:]]|$)' ;;
  esac
  for pid in $(pgrep -f "$pattern" 2>/dev/null); do
    [ "/proc/$pid/root" -ef / ] && printf '%s\n' "$pid"
  done
}
stop_unit() {
  local sid
  if [ "$1" = emulationstation ] && sid=$(cat /run/.a36-frontend.sid 2>/dev/null) && [ -n "$sid" ]; then
    stop_frontend "$sid"; return
  fi
  for pid in $(unit_pids "$1"); do kill "$pid" 2>/dev/null || :; done
}
# A DavOS guest keeps running across an ES stop (see the session script).
# Like systemd's control group, end the frontend's whole session and wait for
# it (ES saves its lists on TERM). A caller inside it ends too, as under
# systemd; this client stays until the session is gone, to escalate.
stop_frontend() {
  local sid=$1 p stat left now rest term=1 kill=
  case "$sid" in ''|*[!0-9]*) return 1 ;; esac
  read -r now rest < /proc/uptime; now=${now%%.*}
  kill=$((now + 20))
  while :; do
    left=
    for p in /proc/[0-9]*; do
      [ "${p#/proc/}" != "$$" ] || continue
      { IFS= read -r stat < "$p/stat"; } 2>/dev/null || continue
      set -- ${stat##*) }
      [ "${4:-}" = "$sid" ] || continue
      case "$1" in Z|X) continue ;; esac
      left="$left ${p#/proc/}"
    done
    [ -n "$left" ] || return 0
    read -r now rest < /proc/uptime; now=${now%%.*}
    if [ "$term" = 1 ]; then kill -TERM $left 2>/dev/null; term=0
    elif [ "$now" -ge "$((kill + 5))" ]; then return 1
    elif [ "$now" -ge "$kill" ]; then kill -KILL $left 2>/dev/null; fi
    sleep 0.1
  done
}

case "$verb" in
  poweroff|halt|suspend|reboot)
    [ "$#" = 0 ] || { echo "systemctl: $verb takes no units" >&2; exit 2; }
    case "$verb" in
      suspend)
        # Short power press = sleep, not exit. Hold the session and leave the
        # frontend running; the broker performs a real SoC suspend-to-RAM and
        # wakes on the power key. dArkOSen's long press sends poweroff instead.
        # DavMP3 grabs the power button for its screen-off natively; a guest's
        # grab does not reach Android's input core, so ogage still sees it.
        if [ -f /run/.a36-davos ] && pgrep -x davmp3 >/dev/null 2>&1; then exit 0; fi
        : > /run/.a36-session-sleep || exit 1
        exit 0 ;;
      reboot)
        : > /run/.a36-session-reboot || exit 1 ;;
      *)
        # Only an explicit guest power request may shut the host down. Audio
        # safety guards also end sessions, and must always return to Android.
        printf '%s pid=%s parent=%s\n' "$verb" "$$" "$PPID" > /run/.a36-session-poweroff || exit 1
        : > /run/.a36-session-exit || exit 1 ;;
    esac
    stop_unit emulationstation
    exit 0 ;;
  start|restart|stop|is-active) [ "$#" -gt 0 ] || { echo 'systemctl: missing unit' >&2; exit 2; } ;;
  *) echo "systemctl: unsupported verb $verb" >&2; exit 2 ;;
esac
rc=0
for unit do
  case "$unit" in
    emulationstation|emulationstation.service) unit=emulationstation ;;
    # ArkOS names the same controller daemon unit oga_events.
    ogage|ogage.service|oga_events|oga_events.service) unit=ogage ;;
    *) echo "systemctl: unsupported unit $unit" >&2; rc=4; continue ;;
  esac
  case "$verb" in
    stop)
      # A deliberate stop can cover unbounded sync/maintenance. Keep the broker
      # from treating the ensuing exit as a crash until start/restart or poweroff.
      if [ "$unit" = emulationstation ]; then
        : > /run/.a36-es-stopped || exit 1
        rm -f /run/.a36-es-start
      fi
      stop_unit "$unit" ;;
    start|restart)
      if [ "$unit" = emulationstation ]; then
        if [ -f /run/.a36-es-stopped ]; then
          # Stopped already: start only. The frontend loop (DavOS) launches a
          # new ES at once, and stopping here could end that one.
          : > /run/.a36-es-start || exit 1
          rm -f /run/.a36-es-stopped
        else
          : > /run/.a36-es-restart || exit 1
          stop_unit "$unit"
        fi
      else
        stop_unit "$unit"
        # This policy is prepared by the broker, also for emulator return paths
        # that call systemctl directly instead of start_hotkeys.
        if [ -f /run/.a36-handoff ] && [ ! -f /run/.a36-muted ]; then
          # Drop unopenable (ENXIO) input nodes so ogage does not unwrap-crash on
          # relaunch; see andr36oid-guest.sh for the full rationale.
          for _n in /dev/input/event*; do [ -e "$_n" ] || continue; ( exec 3<"$_n" ) 2>/dev/null || rm -f "$_n"; done
          PATH=/run/andr36oid-audio-bin:$PATH setsid /usr/local/bin/ogage >/dev/null 2>&1 &
        fi
      fi ;;
    is-active)
      if [ -n "$(unit_pids "$unit")" ]; then
        [ "$quiet" = 1 ] || echo active
      else
        [ "$quiet" = 1 ] || echo inactive
        [ "$rc" != 0 ] || rc=3
      fi ;;
  esac
done
exit "$rc"
SHIM
  chmod 0755 "$dst" || return 1
  log "installed subsystem systemctl shim (lifecycle verbs -> real actions)"
}

prime_udev() {
  [ "$HANDOFF" = 1 ] || return 0
  # RetroArch's udev joypad driver only opens input devices udev has tagged
  # ID_INPUT_JOYSTICK, which it reads from /run/udev/data/c<major>:<minor>. Booting udevd
  # to produce those tags does NOT work in this container -- its uevent netlink is blocked
  # (hardware-confirmed: the daemon starts but /run/udev/data stays empty), so RA finds
  # zero joypads ("[udev] Couldn't open any joypads ... /run/udev/?") and every libretro
  # core runs with a dead gamepad. Seed the tag directly for each input event node the
  # kernel also exposes a joystick (jsN) for: that is exactly what RA's enumerate filter
  # matches on; RA then opens the node and reads the button/axis map itself. The file
  # format mirrors a real udev db entry (udev 255). ES is unaffected (SDL2 scans evdev).
  local sysdev cand js devnum name n=0
  mkdir -p "$ROOT/run/udev/data" 2>/dev/null || return 0
  for sysdev in /sys/class/input/event*; do
    [ -r "$sysdev/dev" ] || continue
    js=""
    for cand in "$sysdev"/device/js*; do [ -e "$cand" ] && { js=$cand; break; }; done
    [ -n "$js" ] || continue
    devnum=$(cat "$sysdev/dev" 2>/dev/null) || continue
    printf 'I:1\nE:ID_INPUT=1\nE:ID_INPUT_JOYSTICK=1\nV:1\n' \
      > "$ROOT/run/udev/data/c$devnum" 2>/dev/null || continue
    n=$((n+1))
    name=$(cat "$sysdev/device/name" 2>/dev/null)
    log "udev: tagged ${name:-input} (c$devnum) ID_INPUT_JOYSTICK for RetroArch"
  done
  log "udev: seeded joystick tags for $n input device(s)"
}

# Populate the container /dev. toybox mount cannot bind a non-directory source
# (it tries to loop-mount it and fails with "losetup ... Invalid argument"), so
# device nodes are recreated with mknod in the tmpfs /dev (which is not nodev);
# only directories are bind-mounted.
add_dev() {
  local src="/dev/$1" dst="$ROOT/dev/$1" maj min
  [ -e "$src" ] || return 0
  if [ -d "$src" ]; then
    mkdir -p "$dst" || return 1
    local child
    for child in "$src"/*; do
      [ -c "$child" ] || continue
      add_dev "${child#/dev/}" || return 1
    done
    return 0
  fi
  maj=$(stat -c '%t' "$src"); min=$(stat -c '%T' "$src")
  case "$(stat -c '%F' "$src")" in
    "block special file") mknod -m 0660 "$dst" b "$((0x$maj))" "$((0x$min))" ;;
    *)                    mknod -m 0666 "$dst" c "$((0x$maj))" "$((0x$min))" ;;
  esac
}
# DavOS's Mali userspace allocates through dma_heap. Android 11 may
# expose the kernel class without creating the character devices. Only
# populate the guest's fresh /dev, after either device setup path.
davos_dma_heaps() {
  local heap path pair major minor
  [ "$HANDOFF" = 1 ] || return 0
  davos_rootfs || return 0
  for heap in system system-uncached system-dma32 system-uncached-dma32 cma cma-uncached; do
    path=/sys/class/dma_heap/$heap/dev
    [ -f "$path" ] || continue
    IFS= read -r pair < "$path" || return 1
    major=${pair%%:*}; minor=${pair#*:}
    case "$major" in ''|*[!0-9]*) return 1 ;; esac
    case "$minor" in ''|*[!0-9]*) return 1 ;; esac
    [ "$major:$minor" = "$pair" ] || return 1
    mkdir -p "$ROOT/dev/dma_heap" || return 1
    mknod -m 0666 "$ROOT/dev/dma_heap/$heap" c "$major" "$minor" || return 1
  done
  return 0
}
bind_core() {
  local n native=0 helper="${GUEST:-/system/bin/andr36oid-guest}" rc
  mkdir -p "$ROOT/dev" "$ROOT/proc" "$ROOT/sys" "$ROOT/tmp" "$ROOT/run" || return 1
  # A separate /dev keeps shm and hidden display nodes local to this container.
  # Binding Android's whole /dev would create /dev/shm on the host as well.
  mount -t tmpfs -o mode=0755,nosuid tmpfs "$ROOT/dev" || return 1
  track_mount "$ROOT/dev" || return 1
  if [ -x "$helper" ]; then
    if "$helper" --populate-dev "$ROOT" "$HANDOFF"; then native=1
    else rc=$?; [ "$rc" = 2 ] || return "$rc"; fi
  fi
  if [ "$native" != 1 ]; then
  for n in null zero full random urandom tty ptmx; do
    add_dev "$n" || return 1
  done
  if [ "$HANDOFF" = 1 ]; then
    # ion is the Mali GPU buffer allocator on this 4.19 kernel (no /dev/dma_heap):
    # without it EGL/GLES cannot allocate and EmulationStation spins without ever
    # rendering. rga (2D blit) and mpp_service (video codec) are what ports need.
    for n in input snd dri mali0 mali graphics uinput tty0 tty1 ion rga mpp_service; do
      add_dev "$n" || return 1
    done
    [ -e "$ROOT/dev/graphics/fb0" ] && ln -s graphics/fb0 "$ROOT/dev/fb0"
  fi
  fi
  davos_dma_heaps || return 1
  # /dev/console: init may reopen it after replacing stdout, so a /proc/self/fd/1
  # symlink would silently follow its new stdout. toybox mount cannot bind the
  # logging FIFO either (a non-directory source loop-mounts and fails), so make a
  # FIFO in the container /dev and forward it into the same log stream.
  if [ "${STAGE_ONLY:-0}" = 1 ]; then
    mkfifo -m 0666 "$ROOT/dev/console" || return 1
  else
    start_session_console || return 1
  fi
  ln -s /proc/self/fd "$ROOT/dev/fd"
  ln -s /proc/self/fd/0 "$ROOT/dev/stdin"
  ln -s /proc/self/fd/1 "$ROOT/dev/stdout"
  ln -s /proc/self/fd/2 "$ROOT/dev/stderr"
  mkdir -p "$ROOT/dev/shm"
  mount -t tmpfs -o mode=1777,nosuid,nodev tmpfs "$ROOT/dev/shm" || return 1
  track_mount "$ROOT/dev/shm" || return 1
  bind_mount /proc "$ROOT/proc" || return 1
  mount -t sysfs -o ro,nosuid,nodev,noexec sysfs "$ROOT/sys" || return 1
  track_mount "$ROOT/sys" || return 1
  mkdir -p "$ROOT/dev/pts"
  mount -t devpts -o newinstance,ptmxmode=0666,mode=0620 devpts "$ROOT/dev/pts" || return 1
  track_mount "$ROOT/dev/pts" || return 1
  rm -f "$ROOT/dev/ptmx"; ln -s pts/ptmx "$ROOT/dev/ptmx"
  mount -t tmpfs -o mode=0755,nosuid,nodev tmpfs "$ROOT/run" || return 1
  track_mount "$ROOT/run" || return 1
  mount -t tmpfs -o mode=1777,nosuid,nodev tmpfs "$ROOT/tmp" || return 1
  track_mount "$ROOT/tmp" || return 1
  guest_speed_nodes
}

# /sys is read-only in the guest, Android keeps the clocks. dArkOS ends every game by
# writing three governors; when that fails EmulationStation takes the game for crashed
# and counts neither the play nor the time. The guest gets files of its own there.
guest_speed_nodes() {
  local n file i=0 sys=${A36_SYSFS:-/sys}
  mkdir -p -m 0755 "$ROOT/dev/.andr36oid-speed" || return 0
  for n in devices/system/cpu/cpufreq/policy0/scaling_governor \
      devices/platform/ff400000.gpu/devfreq/ff400000.gpu/governor \
      devices/platform/dmc/devfreq/dmc/governor; do
    i=$((i + 1)); file=$ROOT/dev/.andr36oid-speed/$i
    [ -f "$ROOT/sys/$n" ] || continue
    if ! { cat "$sys/$n" > "$file" && chmod 0666 "$file" && bind_mount "$file" "$ROOT/sys/$n"; } 2>/dev/null; then
      log "speed setting $n stays read-only in the guest"
    fi
  done
  return 0
}

# Kill everything running inside the subsystem (EmulationStation and whatever it
# launched - an emulator that hangs holds /dev/dri/card0's DRM master, so just
# restarting SurfaceFlinger would not get the display back). Identify them by
# their chroot root pointing into $ROOT. Never kill unrelated DRM clients.
kill_subsystem_payload() {
  "${GUEST:-/system/bin/andr36oid-guest}" --kill-guest-root "$ROOT"
}

kill_subsystem() {
  local survivors
  # SIGKILL is asynchronous. Wait for guest FDs to close, including orphaned
  # descendants discovered by their private root.
  if ! survivors=$("${GUEST:-/system/bin/andr36oid-guest}" --stop-guest-root "$ROOT" 2>&1); then
    log "guest processes did not exit: ${survivors:-no process details}"
    return 1
  fi
}

# Called with the broker's storage/operation locks held, before guest userspace
# starts or once the runner and all guest processes have stopped.
settle_session_gamelists() {
  [ "${OPERATION_LOCKED:-0}" = 1 ] && [ -s "$STATE/roms-map" ] && mounted_at "$ROOT" || return 0
  local helper=${DIRECT_HELPER:-/system/bin/andr36oid-direct}
  if [ "$1" = return ] && command -v finish_es_config >/dev/null; then finish_es_config; fi
  [ -x "$helper" ] || return 0
  timeout -k 1 8 "$helper" gamelist-settle "$STATE" "$CONTROL" "$ROOT" "$1" ||
    log "game list and collection settle deferred"
}

# --- teardown (idempotent) ----------------------------------------------------
# Host shells keep Android's root, so kill_subsystem's chroot sweep cannot see
# the session runner, its marker watcher, or the console FIFO forwarder. Publish
# their PID/start-time/boot identity before admitting work, also for guardian
# recovery after the original broker has died.
record_session_worker() {
  local role pid stamp boot
  role=$1; pid=$2
  stamp=$(process_start_time "$pid") || return 1
  boot=$(cat /proc/sys/kernel/random/boot_id) || return 1
  printf '%s %s %s\n' "$pid" "$stamp" "$boot" > "$STATE/session.$role.tmp" &&
    mv -f "$STATE/session.$role.tmp" "$STATE/session.$role"
}
await_session_worker() {
  local role pid rest identity tries=0
  role=$1
  read -r pid rest < /proc/self/stat
  identity="$pid $(process_start_time "$pid") $(cat /proc/sys/kernel/random/boot_id)"
  while session_active; do
    [ "$(cat "$STATE/session.$role" 2>/dev/null)" != "$identity" ] || return 0
    tries=$((tries+1)); [ "$tries" -lt 100 ] || return 1
    sleep 0.1
  done
  return 1
}
start_session_console() {
  [ -p "$ROOT/dev/console" ] || mkfifo -m 0666 "$ROOT/dev/console" || return 1
  forward_session_console 2>/dev/null & CONSOLE_FWD=$!
  record_session_worker console "$CONSOLE_FWD"
}
forward_session_console() {
  trap - EXIT HUP INT TERM
  await_session_worker console || return 1
  while [ -p "$ROOT/dev/console" ]; do
    cat "$ROOT/dev/console" || break
  done >> "$STATE/session.fifo"
}
run_session_worker() {
  trap - EXIT HUP INT TERM
  await_session_worker runner || return 1
  run_session
}
stop_session_workers() {
  local role pid stamp boot extra survivors failed=0
  stop_direct_network || failed=1
  for role in runner console; do
    [ -f "$STATE/session.$role" ] || continue
    if ! read -r pid stamp boot extra < "$STATE/session.$role" || [ -n "$extra" ]; then
      log "invalid $role worker identity; retaining recovery journal"
      failed=1; continue
    fi
    if ! survivors=$("${GUEST:-/system/bin/andr36oid-guest}" --stop-worker-tree "$pid" "$stamp" "$boot" 2>&1); then
      log "$role worker tree did not stop: ${survivors:-no process details}"
      failed=1; continue
    fi
    # The identity check is in the helper. A stale journal must not wait on
    # an unrelated child that happens to reuse the recorded PID.
    log "teardown: $role worker checked"
    rm -f "$STATE/session.$role" "$STATE/session.$role.tmp" || failed=1
  done
  return "$failed"
}

# New ConnectivityService instances reuse netIds, so reset netd's bookkeeping.
# Runtime fullscreen sessions may keep Android's own healthy Wi-Fi services.
# A cold direct boot must retire its native supplicant before the framework's
# HAL resets the adapter; adopting its old driver fds can strand association.
# net-save and net-refresh around the netd reset. The container wrapper prepares its cgroups
# first (about 0.5 s a call on the R36XX). With no container installed only the route that keeps
# adb reachable is left to do, so call that part directly; the background service removes it.
return_route() {
  local mode=$1 limit=$2 home=${A36_CONTAINER_HOME:-/data/misc/andr36oid-containers} f
  local net=${BG_NET:-/system/bin/andr36oid-container-net.sh}
  if [ "${BG_INIT:-/system/bin/andr36oid-container-init.sh}" = /system/bin/andr36oid-container-init.sh ] &&
     [ -x "$net" ] && [ -d "$home" ] &&
     [ -f /dev/memcg/memory.limit_in_bytes ] && [ -f /dev/cpuctl/cpu.shares ]; then
    for f in "$home"/containers/*/descriptor; do
      [ ! -f "$f" ] || { net=; break; }
    done
    if [ -n "$net" ]; then
      A36_CONTAINER_HOME=$home timeout -k 1 "$limit" /system/bin/sh "$net" "$mode-return" >/dev/null 2>&1 || :
      # Both times: a service that is just stopping itself misses the first start.
      [ ! -f "$home/network-return" ] || setprop ctl.start andr36oid-background 2>/dev/null || :
      return 0
    fi
  fi
  if [ -x "${BG_INIT:-/system/bin/andr36oid-container-init.sh}" ]; then
    timeout -k 1 "$limit" /system/bin/sh "${BG_INIT:-/system/bin/andr36oid-container-init.sh}" "net-$mode" >/dev/null 2>&1 || :
  fi
}
restore_android_network() {
  [ ! -f "$STATE/session.network-restored" ] || return 0
  local service state services keep_link=0
  if [ "${A36_DIRECT_BOOT:-0}" != 1 ] &&
     [ "$(cat /sys/class/net/wlan0/carrier 2>/dev/null)" = 1 ] &&
     ip -4 addr show dev wlan0 | grep -q 'inet '; then keep_link=1; fi
  services='wpa_supplicant vendor.wifi_hal_legacy wificond netd'
  [ "$keep_link" != 1 ] || services=netd
  [ "$keep_link" != 1 ] || return_route save 2
  for service in $services; do
    state=$(getprop "init.svc.$service")
    if [ -z "$state" ]; then
      case "$service" in netd|wificond) log "missing required network service: $service"; return 1;; *) continue;; esac
    fi
    setprop ctl.stop "$service" 2>/dev/null || return 1
    wait_service_stopped "$service" || return 1
  done
  for service in netd wificond vendor.wifi_hal_legacy; do
    state=$(getprop "init.svc.$service")
    [ -n "$state" ] || continue
    [ "$state" != running ] || continue
    setprop ctl.start "$service" 2>/dev/null || return 1
    wait_service_running "$service" || return 1
  done
  # netd Init flushes all non-local policy rules. Repair our guests now, without
  # waiting for system_server or boot_completed; the manager also retries.
  return_route refresh 4
  : > "$STATE/session.network-restored" || return 1
  log "network: reset netd; retained Wi-Fi link=$keep_link; background routing reconciled"
}

enable_hardware_master() {
  # Direct boot has no Android stream to seed. 235 is its existing default.
  local level=${1:-235}
  if /system/bin/tinymix -D 0 "Master Playback Volume" "$level" >/dev/null 2>&1; then
    # Record intent before enabling, so interrupted sessions are recoverable.
    if : > "$STATE/session.hw-master"; then
      if /system/bin/tinymix -D 0 "Playback Hardware Master Switch" 1 >/dev/null 2>&1; then
        log "hardware master enabled"
      else
        log "hardware master switch unavailable"
      fi
    fi
  else
    log "hardware master unavailable; continuing without it"
  fi
  return 0
}

# Audible sessions have exactly one host route owner. Never enter this worker
# for night mute: its existing OFF/zero watchdog and admission stay independent.
audio_route_target() {
  local model force state
  model=$(tr -d '\000' 2>/dev/null < "${A36_DT_MODEL:-/proc/device-tree/model}") || model=
  force=$(cat "${A36_FORCE_SPK_HP:-/sys/module/snd_soc_rk817/parameters/force_spk_hp}" 2>/dev/null) || force=
  case "$force:$model" in
    Y:*|1:*|*:"R36S clone Soy Sauce V04, Panel 2 (experimental)") echo SPK_HP ;;
    *)
      # Every board with a working jack, clones included: follow the same ALSA
      # jack boolean Android's audio HAL follows. It already includes DT
      # active-low XOR hp_det_flip, so do not invert it again (ogage's historical
      # EV_SW mapping is unsuitable). No readable jack means speaker.
      state=$("$GUEST" --headphone-state 2>/dev/null) || state=
      case "$state" in
        1) echo HP ;;
        *) echo SPK ;;
      esac ;;
  esac
}
audio_route_once() {
  local target current
  # Keep the jack route at volume 0 too: register 255 is already -95 dB, and
  # a path driven OFF while a stream runs leaves the amp undriven (hiss).
  target=$(audio_route_target) || return 1
  current=$(tinymix -D 0 -v "Playback Path" 2>/dev/null) || return 1
  if [ "$current" != "$target" ]; then
    tinymix -D 0 "Playback Path" "$target" >/dev/null 2>&1 || return 1
  fi
  current=$(tinymix -D 0 -v "Playback Path" 2>/dev/null) || return 1
  [ "$current" = "$target" ]
}

seed_guest_music() {
  local level max ceiling spk hp force route base raw
  if [ ! -s "$STATE/levels.music.plan" ]; then
    enable_hardware_master
    return
  fi
  read -r level max ceiling spk hp force < "$STATE/levels.music.plan" || return 1
  route=$(audio_route_target) || return 1
  base=$spk
  if [ "$route" != SPK ]; then
    base=$hp
    [ "$level" -le "$ceiling" ] || level=$ceiling
  fi
  raw=$(/system/bin/andr36oid-pmn-guard --codec-level "$level" "$max" "$base" "$route") || return 1
  tinymix -D 0 "Playback Path" OFF >/dev/null 2>&1 || return 1
  enable_hardware_master "$raw"
  [ "$(tinymix -D 0 -v "Master Playback Volume")" = "$raw $raw" ] || return 1
  case "$(tinymix -D 0 -v "Playback Hardware Master Switch")" in
    On|1) ;;
    *) return 1 ;;
  esac
  printf '%s %s %s %s\n' "$raw" "$max" "$base" "$route" > "$STATE/levels.music.seed" || return 1
  log "levels: guest music index=$level/$max codec=$raw route=$route"
}

capture_guest_levels() {
  local seed max base route raw right music
  [ -s "$STATE/levels.music.seed" ] || return 0
  read -r seed max base route < "$STATE/levels.music.seed" || return 1
  raw=$(tinymix -D 0 -v "Master Playback Volume") || return 1
  read -r raw right <<EOF
$raw
EOF
  [ "$raw" = "$right" ] || return 1
  [ "$raw" != "$seed" ] || return 0
  music=$(/system/bin/andr36oid-pmn-guard --music-index "$raw" "$max" "$base" "$route") || return 1
  printf '%s\n' "$music" > "$STATE/levels.music.return"
}
audio_route_owned() {
  [ "$(cat "$STATE/audio-route.owner" 2>/dev/null)" = "$owner" ] &&
    [ "$(cat "$STATE/session.lock/pid" 2>/dev/null)" = "$owner_pid" ] &&
    recorded_process_alive "$owner_pid" "$owner_start" "$owner_boot"
}
stop_audio_route_guard() {
  local pid stamp boot extra
  rm -f "$STATE/audio-route.owner"
  if [ -r "$STATE/audio-route.pid" ] && read -r pid stamp boot extra < "$STATE/audio-route.pid" &&
     [ -z "$extra" ] && recorded_process_alive "$pid" "$stamp" "$boot"; then
    kill_tracked_tree "$pid" "$stamp" "$boot" || {
      log "audio route worker did not stop; retaining codec snapshots"; return 1;
    }
    wait "$pid" 2>/dev/null || :
  fi
  rm -f "$STATE/audio-route.pid" "$STATE/audio-route.pid.tmp" \
    "$STATE/audio-route.ready" "$STATE/audio-route.failed"
}
start_audio_route_guard() {
  { [ "$HANDOFF" = 1 ] && ! subsystem_muted; } || return 0
  # Snapshot publication and confirmed audio shutdown must precede ALL writes.
  [ -s "$STATE/session.mixer" ] && [ "$DID_HANDOFF" = 1 ] || return 1
  local owner_pid owner_start owner_boot owner pid stamp identity tries=0
  owner_pid=$(cat "$STATE/session.lock/pid") || return 1
  owner_start=$(process_start_time "$owner_pid") || return 1
  owner_boot=$(cat /proc/sys/kernel/random/boot_id) || return 1
  owner="$owner_pid $owner_start $owner_boot"
  stop_audio_route_guard || return 1
  printf '%s\n' "$owner" > "$STATE/audio-route.owner" || return 1
  (
    exec </dev/null >/dev/null 2>&1 3>&- 4>&-
    trap 'exit 0' HUP INT TERM
    read -r pid identity < /proc/self/stat
    identity="$pid $(process_start_time "$pid") $owner_boot"
    while audio_route_owned; do
      [ "$(cat "$STATE/audio-route.pid" 2>/dev/null)" != "$identity" ] || break
      tries=$((tries+1)); [ "$tries" -lt 100 ] || exit 1
      sleep 0.1
    done
    audio_route_owned || exit 1
    if ! seed_guest_music || ! audio_route_once; then : > "$STATE/audio-route.failed"; exit 1; fi
    audio_route_owned || exit 1
    printf '%s\n' "$identity" > "$STATE/audio-route.ready" || exit 1
    tries=0
    while audio_route_owned; do
      sleep 1
      audio_route_owned || break
      if audio_route_once; then tries=0; else tries=$((tries+1)); fi
      if [ "$tries" -ge 3 ]; then
        log "audio route enforcement failed; ending session"
        : > "$STATE/audio-route.failed"
        : > "$ROOT/run/.a36-session-failed"
        : > "$ROOT/run/.a36-session-exit"
        kill_subsystem_payload
        exit 1
      fi
    done
  ) &
  pid=$!
  if ! stamp=$(process_start_time "$pid") ||
     ! printf '%s %s %s\n' "$pid" "$stamp" "$owner_boot" > "$STATE/audio-route.pid.tmp" ||
     ! mv -f "$STATE/audio-route.pid.tmp" "$STATE/audio-route.pid"; then
    [ -z "${stamp:-}" ] || kill_tracked_tree "$pid" "$stamp" "$owner_boot" || :
    stop_audio_route_guard; return 1
  fi
  identity="$pid $stamp $owner_boot"
  while audio_route_owned && recorded_process_alive "$pid" "$stamp" "$owner_boot"; do
    [ ! -f "$STATE/audio-route.failed" ] || break
    if [ "$(cat "$STATE/audio-route.ready" 2>/dev/null)" = "$identity" ]; then
      log "host owns audible session routes (jack polling every second)"
      return 0
    fi
    tries=$((tries+1)); [ "$tries" -lt 100 ] || break
    sleep 0.1
  done
  log "could not establish audible session route; refusing session"
  stop_audio_route_guard
  return 1
}

# Keep the two shareable config files in the image's writable upper before the
# overlay goes away. The queued setup worker can then merge them after teardown.
prepare_retroarch_sync() {
  RA_SYNC_DIR=""
  rm -f "$STATE/retroarch-sync-dir"
  [ "$(getprop persist.andr36oid.subsystem_autosync)" != 0 ] || return 0
  [ "$(getprop persist.andr36oid.sync.retroarch)" = 1 ] || return 0
  if valid_id "${FAMILY:-}"; then
    local descriptor
    descriptor=$(container_descriptor "$FAMILY") || return 0
    [ "$(field "$descriptor" retroarch_sync)" = 1 ] || return 0
  fi
  local dir="$ROOT/home/ark/.config/retroarch" file tmp
  [ -d "$dir" ] && [ "$(readlink -f "$dir")" = "$dir" ] || return 0
  if [ "${MOUNTED:-0}" = 1 ]; then
    for file in retroarch.cfg retroarch-core-options.cfg; do
      [ -L "$dir/$file" ] && return 0
      [ -f "$dir/$file" ] || continue
      tmp=$(mktemp "$dir/.andr36oid-sync.XXXXXX") || return 0
      if ! cp -p "$dir/$file" "$tmp" || ! mv -f "$tmp" "$dir/$file"; then
        rm -f "$tmp"
        log "could not prepare RetroArch settings for sharing"
        return 0
      fi
    done
    RA_SYNC_DIR="$UPPER/home/ark/.config/retroarch"
  else
    RA_SYNC_DIR="$dir"
  fi
}

session_uptime_seconds() {
  local uptime rest
  read -r uptime rest < /proc/uptime
  printf '%s\n' "${uptime%%.*}"
}

# One cpufreq policy serves the RK3326 cluster on both kernels. Save Android's
# policy before handoff, not the value left by a port at return. Journals live
# beside the session journal so a replacement broker can undo an interrupted
# transition. /sys stays read-only in the guest.
cpu_transition_begin() {
  local governor boot saved phase node="${A36_CPU_GOVERNOR:-/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor}"
  [ "$HANDOFF" = 1 ] || return 0
  [ "$(getprop ro.boot.andr36oid_boot_boost)" != 0 ] || return 0
  boot=$(cat /proc/sys/kernel/random/boot_id) || return 0
  if { IFS=' ' read -r saved phase < "$STATE/session.cpu"; } 2>/dev/null && [ "$saved" = "$boot" ]; then
    :
  else
    { IFS= read -r governor < "$node"; } 2>/dev/null || return 0
    case "$governor" in ''|*[!a-zA-Z0-9_-]*) return 0 ;; esac
    # A boot-time performance governor is temporary too. boot_completed hands
    # it to schedutil; do not carry the boot boost into a whole autostart session.
    if [ "$(getprop sys.boot_completed)" != 1 ] && [ "$governor" = performance ]; then governor=schedutil; fi
    printf '%s %s\n' "$boot" "$governor" > "$STATE/session.cpu.tmp" &&
      mv -f "$STATE/session.cpu.tmp" "$STATE/session.cpu" || return 0
  fi
  printf '%s\n' "$1" > "$STATE/session.cpu-boost" || return 0
  if { printf 'performance\n' > "$node"; } 2>/dev/null; then
    log "cpu: $1 transition boost"
  else
    rm -f "$STATE/session.cpu-boost"
    log "cpu: transition boost unavailable"
  fi
}
cpu_transition_end() {
  local saved governor boot current node="${A36_CPU_GOVERNOR:-/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor}"
  [ -f "$STATE/session.cpu-boost" ] || return 0
  boot=$(cat /proc/sys/kernel/random/boot_id) || return 0
  if ! { IFS=' ' read -r saved governor < "$STATE/session.cpu"; } 2>/dev/null; then
    log "cpu: original governor journal unreadable; retaining transition ownership"; return 1
  fi
  if [ "$saved" = "$boot" ]; then
    case "$governor" in ''|*[!a-zA-Z0-9_-]*) return 1 ;; esac
    if ! { IFS= read -r current < "$node"; } 2>/dev/null || [ -z "$current" ]; then
      log "cpu: governor unreadable; retaining transition journal"; return 1
    fi
    # Do not override a governor selected by another owner after our boost.
    if [ "$current" = performance ]; then
      if ! { printf '%s\n' "$governor" > "$node"; } 2>/dev/null; then
        log "cpu: could not restore Android governor $governor"; return 1
      fi
    fi
    log "cpu: transition ended ($1), Android governor $governor"
  fi
  rm -f "$STATE/session.cpu-boost"
}
cpu_transition_finish_return() {
  [ -f "$STATE/session.cpu-boost" ] || { rm -f "$STATE/session.cpu" "$STATE/session.cpu.tmp"; return 0; }
  # WMS requests boot-animation exit only after its windows have drawn. The
  # pre-entry sys.boot_completed is stale during a runtime framework restart.
  # Share the existing return deadline; never add another unbounded wait.
  while [ "$framework_started" = 1 ] && [ "$(session_uptime_seconds)" -lt "$power_deadline" ]; do
    if [ "$(getprop service.bootanim.exit)" = 1 ] &&
       [ "$(getprop init.svc.bootanim)" != running ]; then break; fi
    sleep 1
  done
  cpu_transition_end return || CLEANUP_FAILED=1
  [ -f "$STATE/session.cpu-boost" ] || rm -f "$STATE/session.cpu" "$STATE/session.cpu.tmp"
}

begin_android_power_return() {
  cpu_transition_begin return
  local now
  now=$(session_uptime_seconds)
  power_return_limit=$((now+120))
  power_deadline=$((now+75))
  # Convert the existing lock in place. The kernel timer also protects an
  # interrupted restore and expires independently if recovery itself dies.
  if { printf 'andr36oid-subsystem 135000000000\n' > "${A36_POWER_DIR:-/sys/power}/wake_lock"; } 2>/dev/null; then
    power_timed=1
  else
    log "teardown: could not arm the session wake lock timeout"
  fi
  printf '%s\n' "$((now+135))" > "$STATE/session.lock/power-return-deadline" ||
    log "teardown: could not journal the Android power return deadline"
}


arm_android_framework_return() {
  local now
  now=$(session_uptime_seconds)
  # Storage/display teardown has its own bounded budget. Give the actual
  # framework boot 75 seconds, capped by a 120-second total return budget.
  power_deadline=$((now+75))
  [ "$power_deadline" -le "$power_return_limit" ] || power_deadline=$power_return_limit
  log "teardown: framework readiness deadline=$power_deadline total_limit=$power_return_limit"
}

android_power_return_in_progress() {
  local deadline now
  { read -r deadline < "$STATE/session.lock/power-return-deadline"; } 2>/dev/null || return 1
  case "$deadline" in ''|*[!0-9]*) return 1 ;; esac
  [ "${#deadline}" -le 12 ] || return 1
  now=$(session_uptime_seconds)
  [ "$deadline" -gt "$now" ] && [ "$deadline" -le "$((now+135))" ]
}

finish_android_power_return() {
  local reason="framework restart unavailable" dump
  if [ "$framework_started" = 1 ]; then
    reason="framework power readiness timed out"
    # The boot property can already be 1 from before handoff, and the power
    # Binder is published before systemReady(). Ask the live service for its
    # own boot phase, which also updates power policy and user activity.
    while [ "$(session_uptime_seconds)" -lt "$power_deadline" ]; do
      # Never ask the power service before the window manager has ended the
      # boot animation (service.bootanim.exit goes back to 1, after
      # systemReady). A dump that lands while system_server is still in
      # startBootstrapServices holds the power lock and waits for the activity
      # manager, whose holder waits for the power lock: system_server hangs
      # until its watchdog kills it, about 95 s (R36 Ultra, 2026-12-03).
      if [ "$(getprop init.svc.zygote)" = running ] &&
         [ "$(getprop service.bootanim.exit)" = 1 ] &&
         dump=$(timeout -k 1 2 dumpsys -t 1 power 2>/dev/null) &&
         printf '%s\n' "$dump" | awk '
           /^ *mSystemReady=true$/ {ready=1}
           /^ *mBootCompleted=true$/ {booted=1}
           END {exit !(ready && booted)}'; then
        reason="Android power service ready"
        break
      fi
      sleep 1
    done
  elif [ "$power_timed" = 1 ]; then
    log "teardown: $reason; session wake lock will expire in the kernel"
    return 0
  fi
  if { printf 'andr36oid-subsystem\n' > "${A36_POWER_DIR:-/sys/power}/wake_unlock"; } 2>/dev/null; then
    log "teardown: released session wake lock ($reason)"
  else
    log "teardown: could not release session wake lock ($reason)"
  fi
}

restore_android() {
  [ "$SESSION_OWNED" = 1 ] || return 0
  CLEANUP_FAILED=0
  if [ -f "$STATE/session.restore-complete" ]; then
    PARKED_STAGE=0; [ ! -f "$STATE/prestage.ready" ] || PARKED_STAGE=1
    log "teardown: hardware restore already complete; finishing journal only"
    return 0
  fi
  local levels_left codec_unsafe=0 power_deadline=0 power_timed=0 framework_started=0 power_return_limit=0 network_ready=0 network_failed=0
  local settle_pending=0 network_pending=0
  PARKED_STAGE=0
  case "$(getprop sys.powerctl)" in reboot|reboot,*|shutdown|shutdown,*) FORCE_SHUTDOWN=1;; esac
  if [ "${FORCE_SHUTDOWN:-0}" = 1 ]; then DID_HANDOFF=0; FORCE_UNSTAGE=1; fi
  [ "$DID_HANDOFF" != 1 ] || begin_android_power_return
  if [ "$DID_HANDOFF" = 1 ] && [ ! -f "$STATE/levels.sampled" ]; then
    levels_capture_brightness || log "levels: could not read guest brightness"
    if [ -s "$STATE/levels.brightness.return" ]; then
      awk '{print $1, $2}' "$STATE/levels.brightness.return" > "$STATE/session.live-brightness"
    fi
  fi
  [ "$DID_HANDOFF" != 1 ] || start_return_splash
  # Stop live backlight repair before teardown starts restoring Android's state.
  rm -f "$ROOT/run/.a36-handoff"
  # Invalidate ownership and reap the watchdog before touching the shared codec
  # or restarting Android. This path is shared by EXIT and guardian recovery.
  CLEANUP_FAILED=0
  log "teardown: starting Android restore"
  stop_mute_guard || { CLEANUP_FAILED=1; codec_unsafe=1; }
  stop_audio_route_guard || { CLEANUP_FAILED=1; codec_unsafe=1; }
  log "teardown: audio guards checked"
  stop_session_workers || { CLEANUP_FAILED=1; codec_unsafe=1; }
  phase return-guest kill_subsystem || { CLEANUP_FAILED=1; codec_unsafe=1; }
  log "teardown: guest root checked"
  if [ "$CLEANUP_FAILED" = 0 ]; then
    if [ "${A36_DIRECT_BOOT:-0}" = 1 ]; then
      phase return-gamelists settle_session_gamelists return
    else
      settle_pending=1
    fi
  fi
  if [ "$DID_HANDOFF" = 1 ] && [ "$codec_unsafe" = 0 ] && [ ! -f "$STATE/levels.sampled" ]; then
    capture_guest_levels || log "levels: could not read guest music level"
    : > "$STATE/levels.sampled"
  fi
  # The native parent normally reclaims these. Its durable ownership journal
  # also covers SIGKILL/guardian recovery; never detach by loop number alone.
  if [ -f "$STATE/session.guest-loops" ]; then
    "${GUEST:-/system/bin/andr36oid-guest}" --cleanup-guest-loops "$ROOT" "$STATE/session.guest-loops" || {
      CLEANUP_FAILED=1; log "guest loop cleanup incomplete; retaining ownership journal"
    }
    log "teardown: guest loop cleanup checked"
  fi
  if [ "$DID_HANDOFF" = 1 ] && [ "$codec_unsafe" = 0 ] && [ "$CLEANUP_FAILED" = 0 ]; then
    if [ "${A36_DIRECT_BOOT:-0}" = 1 ]; then
      if phase return-network restore_android_network; then network_ready=1; else network_failed=1; fi
    else
      network_pending=1
    fi
  fi
  if [ -f "$STATE/session.gamma" ] && grep -qx pending "$STATE/session.handoff" 2>/dev/null; then
    # Admission failed before a guest could change gamma. Do not retry the
    # failed DRM acquisition during Android rollback just to replay a snapshot.
    rm -f "$STATE/session.gamma" || CLEANUP_FAILED=1
  fi
  if [ "$CLEANUP_FAILED" = 0 ] && [ "$DID_HANDOFF" = 1 ] && [ -f "$STATE/session.gamma" ]; then
    # Recovery can run after Android has reacquired DRM. Re-establish exclusive
    # display ownership before consuming a retained gamma snapshot.
    stop_android_display || { CLEANUP_FAILED=1; log "pending gamma: display handoff failed"; }
  fi
  if [ "$CLEANUP_FAILED" = 0 ]; then
    phase return-hardware restore_guest_hardware || CLEANUP_FAILED=1
  fi
  if [ "$DID_HANDOFF" = 1 ]; then
    finish_return_splash
    show_splash return || :
  fi
  if [ "$DID_HANDOFF" = 1 ]; then
    # Bring the display back before potentially slow mount/loop cleanup and
    # framework startup. bootanimation waits for SF's Binder service itself.
    # SF also starts bootanim, but only after HWC/RenderEngine initialization;
    # queue it now so the logo can appear as soon as SF accepts surfaces.
    local sf_state
    sf_state=$(getprop init.svc.surfaceflinger)
    # Android's start message says "Returning to andr36oid" for a start shortly after
    # this stamp (kernel uptime in seconds, suspend included like elapsedRealtime).
    local up
    up=$(cut -d. -f1 /proc/uptime 2>/dev/null)
    case "$up" in ''|*[!0-9]*) ;; *) setprop sys.andr36oid.subsystem.returning "$up" 2>/dev/null ;; esac
    # The return cover ends as soon as WMS has drawn Android. Never add the
    # cold-boot artwork's mandatory outro or pause to a framework restart.
    setprop sys.andr36oid.subsystem.return_animation 1 2>/dev/null
    setprop ctl.start "$HWC" 2>/dev/null || CLEANUP_FAILED=1
    # Wait only until init has actually started the compositor helper. A fixed
    # one-second pause delayed every return even when HWC was already running.
    local hwc_tries=0
    while [ "$(getprop "init.svc.$HWC")" != running ] && [ "$hwc_tries" -lt 20 ]; do
      sleep 0.05; hwc_tries=$((hwc_tries+1))
    done
    if [ "$sf_state" != running ]; then
      setprop service.bootanim.exit 0 2>/dev/null || CLEANUP_FAILED=1
    fi
    setprop ctl.start surfaceflinger 2>/dev/null || CLEANUP_FAILED=1
    if [ "$sf_state" != running ]; then
      setprop ctl.start bootanim 2>/dev/null || CLEANUP_FAILED=1
      log "return boot animation requested"
    fi
    # Do not reset sys.boot_completed: this is a runtime restart. WMS requests
    # service.bootanim.exit=1 when its windows are drawn, and SF does so at
    # bootFinished too. A repeated recovery with live SF must not clear that
    # exit request and cover an already restored Android with a new animation.
  fi
  # SurfaceFlinger and the return animation can initialize while netd is reset
  # and the quiet guest's lists are merged. Keep the storage locks until the
  # bounded merge finishes. Neither card unmount nor zygote can start earlier.
  local settle_pid=
  if [ "$settle_pending" = 1 ]; then
    if [ "$network_pending" = 1 ]; then
      phase return-gamelists settle_session_gamelists return &
      settle_pid=$!
    else
      phase return-gamelists settle_session_gamelists return
    fi
  fi
  if [ "$network_pending" = 1 ]; then
    if phase return-network restore_android_network; then network_ready=1; else network_failed=1; fi
  fi
  [ -z "$settle_pid" ] || wait "$settle_pid"
  [ "$network_failed" = 0 ] || CLEANUP_FAILED=1
  prepare_retroarch_sync
  # A framework restart resets vold's volumes. Release card-backed resident
  # mounts before that reset; the ordinary post-return job rebuilds the cache.
  if [ "$DID_HANDOFF" != 1 ] && [ "$CLEANUP_FAILED" = 0 ] && command -v prestage_park >/dev/null && prestage_park; then
    :
  else
  phase return-mounts release_recorded_session_mounts || CLEANUP_FAILED=1
  phase return-rootfs-loop release_session_loop || { CLEANUP_FAILED=1; log "could not release owned session loop"; }
  if [ "${A36_DIRECT_BOOT:-0}" = 1 ]; then
    [ "${FORCE_SHUTDOWN:-0}" = 1 ] || direct_open_android
    direct_release_card || { CLEANUP_FAILED=1; direct_dirty games_volume_release; }
  fi
  [ "$CLEANUP_FAILED" != 0 ] || prestage_forget || CLEANUP_FAILED=1

  fi

  if [ "$CLEANUP_FAILED" = 0 ] && [ -n "$RA_SYNC_DIR" ]; then
    printf '%s\n' "$RA_SYNC_DIR" > "$STATE/retroarch-sync-dir.tmp" &&
      mv -f "$STATE/retroarch-sync-dir.tmp" "$STATE/retroarch-sync-dir"
  fi
  # vold must be able to finish reset before Android's power service is ready.
  # All payloads, codec ownership and card mounts have been released here. Keep
  # the operation/session locks until final bookkeeping so no new launch races it.
  if [ "$DID_HANDOFF" = 1 ] && [ "$CLEANUP_FAILED" = 0 ]; then
    if setprop sys.andr36oid.subsystem.session ended; then
      log "teardown: guest storage released before Android framework restart"
      # A clean stop/start skips init's zygote=restarting crash trigger.
      # Arm the same delayed check for unmountable volumes on zygote=running.
      setprop sys.andr36oid.cardremount_pending 1 2>/dev/null ||
        log "teardown: could not schedule the card remount check"
    else CLEANUP_FAILED=1; fi
  fi
  if [ "$DID_HANDOFF" = 1 ]; then
    # handoff() stopped joyMouse alongside the framework, but the bare `start`
    # below only revives netd/surfaceflinger/zygote/zygote_secondary. joyMouse is
    # class main with no onrestart hook, so without this it stays dead after a
    # session: FN+X still toggles sys.joymouse.active (PhoneWindowManager rides
    # the restarted zygote) but no daemon drives the cursor. Input is independent
    # of the codec, so restart it even on the audio-withheld recovery path.
    setprop ctl.start joyMouse 2>/dev/null || CLEANUP_FAILED=1
    if [ "$codec_unsafe" = 0 ] && [ "$CLEANUP_FAILED" = 0 ] && [ ! -f "$STATE/session.mixer" ]; then
      if [ "$network_ready" = 1 ]; then
        if [ "${A36_DIRECT_BOOT:-0}" = 1 ]; then direct_open_android || CLEANUP_FAILED=1; fi
        # The power poll waits for this to come back to 1 (performEnableScreen).
        setprop service.bootanim.exit 0 2>/dev/null
        if [ "${A36_DIRECT_BOOT:-0}" != 1 ] &&
           ! phase return-display-ready wait_android_display &&
           ! phase return-display-recovery recover_android_display; then
          log "Android display did not respond after restart; retaining recovery journal"
          CLEANUP_FAILED=1
        elif phase return-framework-start start 2>/dev/null; then
          framework_started=1
          arm_android_framework_return
        else CLEANUP_FAILED=1; fi
      else
        CLEANUP_FAILED=1
        log "network reset failed; retaining journal and withholding framework restart until recovery"
      fi
    else
      # A stuck codec worker or guest may still have an in-flight audio ioctl.
      # Recover the display, but leave Android audio stopped until recovery.
      log "display recovery requested; audio/framework restart withheld until cleanup succeeds"
    fi
  fi
  if [ "${A36_DIRECT_BOOT:-0}" = 1 ] && [ "${FORCE_SHUTDOWN:-0}" != 1 ]; then
    direct_open_android
    [ "$CLEANUP_FAILED" = 0 ] || direct_dirty session_cleanup
  fi
  if [ "$DID_HANDOFF" = 1 ]; then
    phase return-power-ready finish_android_power_return
    if [ "$framework_started" = 1 ]; then
      # Android answers slowly right after its start (R36XX: 10 s were not enough)
      levels_left=$((power_return_limit + 10 - $(session_uptime_seconds)))
      [ "$levels_left" -le 30 ] || levels_left=30
      [ "$levels_left" -ge 10 ] || levels_left=10
      levels_wait_apply "$levels_left" || log "levels: Android level update timed out"
    fi
    cpu_transition_finish_return
    setprop sys.andr36oid.subsystem.return_animation 0 2>/dev/null
  else
    cpu_transition_end "handoff cancelled" || CLEANUP_FAILED=1
    [ -f "$STATE/session.cpu-boost" ] || rm -f "$STATE/session.cpu" "$STATE/session.cpu.tmp"
  fi
  return 0
}

session_active() {
  local pid stamp
  [ "$(cat "$STATE/session.lock/boot_id" 2>/dev/null)" = "$(cat /proc/sys/kernel/random/boot_id)" ] || return 1
  pid=$(cat "$STATE/session.lock/pid" 2>/dev/null)
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  stamp=$(cat "$STATE/session.lock/start_time" 2>/dev/null)
  [ -z "$stamp" ] || [ "$stamp" = "$(process_start_time "$pid")" ] || return 1
  kill -0 "$pid" 2>/dev/null
}

recover_session() {
  [ -d "$STATE/session.lock" ] || return 0
  local held=${OPERATION_LOCKED:-0} rc=0
  [ "$held" = 1 ] || acquire_operation recover || return 1
  recover_session_locked "$@" || rc=$?
  if [ "$held" != 1 ]; then operation_done "$rc"; release_operation; fi
  return "$rc"
}
recover_session_locked() {
  [ -d "$STATE/session.lock" ] || return 0
  # A guardian for an older session must never tear down its replacement.
  [ -z "${1:-}" ] || [ "$(cat "$STATE/session.lock/pid" 2>/dev/null)" = "$1" ] || return 0
  if [ "$(cat "$STATE/session.lock/boot_id" 2>/dev/null)" != "$(cat /proc/sys/kernel/random/boot_id)" ]; then
    # /data survives reboot, mounts and PIDs do not. Never detach a loop or kill
    # a recycled PID from a previous boot based on its old metadata.
    if ! rm -f "$STATE/session.guest-loops" "$STATE/session.guest-loops.tmp" "$STATE/session.mixer" "$STATE/session.gamma" "$STATE/session.brightness" "$STATE/session.network-restored" "$STATE/session.runner" "$STATE/session.runner.tmp" "$STATE/session.console" "$STATE/session.console.tmp" "$STATE/session.direct-network" "$STATE/session.direct-network.tmp" "$STATE/session.handoff" "$STATE/session.fifo" "$STATE/session.hw-master" "$MUTE_PIDFILE" "$STATE/mute-guard.owner" "$STATE/audio-route.owner" "$STATE/audio-route.pid" "$STATE/audio-route.pid.tmp" "$STATE/audio-route.ready" "$STATE/audio-route.failed" "$STATE/session.lock/pid" "$STATE/session.lock/boot_id" "$STATE/session.lock/start_time" "$STATE/session.lock/power-return-deadline" ||
       ! rmdir "$STATE/session.lock" 2>/dev/null; then
      setprop sys.andr36oid.subsystem.session cleanup_failed 2>/dev/null
      return 1
    fi
    rm -f "$STATE/session.loop" "$STATE/session.mounts" "$STATE/prestage.ready" "$STATE/prestage.boot" "$STATE/session.restore-complete" "$STATE/session.cpu" "$STATE/session.cpu.tmp" "$STATE/session.cpu-boost"
    levels_reset
    setprop sys.andr36oid.subsystem.session ended 2>/dev/null
    return 0
  fi
  log "teardown: recovering journal for broker $(cat "$STATE/session.lock/pid" 2>/dev/null)"
  SESSION_OWNED=1
  [ -f "$STATE/session.handoff" ] && { DID_HANDOFF=1; ATTEMPT_HANDED_OFF=1; }
  LOOPDEV=$(awk '{print $1; exit}' "$STATE/session.loop" 2>/dev/null)
  STAGE_COMPLETE=0
  restore_android
  if [ "$CLEANUP_FAILED" = 0 ]; then : > "$STATE/session.restore-complete"; fi
  if [ "$CLEANUP_FAILED" = 0 ] && [ "${PARKED_STAGE:-0}" != 1 ]; then
    rm -f "$STATE/session.loop" "$STATE/session.mounts"
  fi
  if [ "$CLEANUP_FAILED" = 0 ]; then
    if ! rm -f "$STATE/session.network-restored" "$STATE/session.runner" "$STATE/session.runner.tmp" "$STATE/session.console" "$STATE/session.console.tmp" "$STATE/session.direct-network" "$STATE/session.direct-network.tmp" "$STATE/session.handoff" "$STATE/session.fifo" "$STATE/session.lock/pid" "$STATE/session.lock/boot_id" "$STATE/session.lock/start_time" "$STATE/session.lock/power-return-deadline" ||
       ! rmdir "$STATE/session.lock" 2>/dev/null; then CLEANUP_FAILED=1; fi
  fi
  if [ "$CLEANUP_FAILED" = 0 ]; then
    setprop sys.andr36oid.subsystem.session ended 2>/dev/null
    # A recovered (crashed/killed) session may have installed or removed ports
    # before dying; we cannot know, so refresh Daijishou's library (idempotent).
    setprop sys.andr36oid.ports_changed 1 2>/dev/null
    setprop sys.andr36oid.subsystem_changed 1 2>/dev/null
  else
    setprop sys.andr36oid.subsystem.session cleanup_failed 2>/dev/null
    return 1
  fi
  SESSION_OWNED=0; DID_HANDOFF=0; LOOPDEV=""; BOUND=""
}

# The marker belongs to this boot's /dev only. A timeout or failed step
# leaves no success signal and vold can retry under its own deadline.
shutdown_note() {
  ( printf '<6>andr36oid-shutdown: %s\n' "$1" > /dev/kmsg ) 2>/dev/null || :
}
shutdown_release() {
  local power
  power=$(getprop sys.powerctl)
  case "$power" in
    reboot,userspace*|"") return 1 ;;
    shutdown|shutdown,*|reboot|reboot,*) ;;
    *) return 1 ;;
  esac
  publish prestage_block shutdown || return 1
  if [ "$1" = shutdown ]; then
    shutdown_note drain
    background_shutdown || return 1
  fi
  shutdown_note unstage
  FORCE_SHUTDOWN=1; FORCE_UNSTAGE=1
  stop_session || return 1
  [ "$(prop prestaged)" = 0 ] || return 1
  mkdir -m 0700 /dev/andr36oid-shutdown-released || return 1
  shutdown_note released
}

stop_session() {
  local pid tries=0
  pid=$(cat "$STATE/session.lock/pid" 2>/dev/null)
  if session_active; then
    if ! android_power_return_in_progress; then
      log "teardown: stop requested for broker $pid"
      kill -TERM "$pid" 2>/dev/null
    fi
    # A normal broker in its bounded power return can take much longer than
    # the ten seconds allowed for an unresponsive session to begin teardown.
    while session_active && { [ "$tries" -lt 10 ] || android_power_return_in_progress; }; do
      sleep 1
      tries=$((tries+1))
    done
    if session_active; then
      log "teardown: broker $pid still active after stop wait; forcing recovery"
      kill -KILL "$pid" 2>/dev/null
    fi
  fi
  # The broker may have been killed above in the middle of its own rescue.
  recover_session "$pid" || { rescue_failed_return; return 1; }
  if [ "${FORCE_UNSTAGE:-0}" = 1 ]; then prestage_command unstage; fi
}

# History is best effort and never owns session lifecycle. Three sessions of
# three 64 KiB tails plus one staging copy stay below 1 MiB, including metadata.
# A failed snapshot leaves active logs in append mode rather than erasing them.
history_index() {
  local h="$STATE/log-history" slot
  (
    printf 'version=1\ncurrent session.history subsystem.log boot.log session.out\n'
    for slot in 1 2 3; do
      [ -d "$h/$slot" ] || continue
      printf 'previous %s %s/session.info %s/subsystem.log %s/boot.log %s/session.out\n' \
        "$slot" "$slot" "$slot" "$slot" "$slot"
      [ ! -f "$h/$slot/session.info" ] || tail -c 512 "$h/$slot/session.info"
      printf '\n'
    done
  ) > "$h/index.tmp" && chmod 0644 "$h/index.tmp" && mv -f "$h/index.tmp" "$h/index.txt"
}

history_archive() {
  (
    local h="$STATE/log-history" file prior=0
    [ ! -L "$h" ] || exit 1
    mkdir -p "$h" && chmod 0755 "$STATE" "$h" || exit 1
    # An interrupted unpublished snapshot is disposable; published slots survive.
    rm -rf "$h/.pending" || exit 1
    for file in subsystem.log boot.log session.out session.history; do
      [ ! -f "$STATE/$file" ] || prior=1
    done
    if [ "$prior" = 0 ]; then history_index; exit $?; fi
    mkdir "$h/.pending" || exit 1
    trap 'rm -rf "$h/.pending"' EXIT
    for file in subsystem.log boot.log session.out; do
      if [ -f "$STATE/$file" ] && [ ! -L "$STATE/$file" ]; then
        tail -c 65536 "$STATE/$file" > "$h/.pending/$file" || exit 1
      fi
    done
    if [ -f "$STATE/session.history" ] && [ ! -L "$STATE/session.history" ]; then
      tail -c 512 "$STATE/session.history" > "$h/.pending/session.info" || exit 1
    else
      printf 'start=unknown\nend=unknown\nresult=interrupted-or-legacy\n' > "$h/.pending/session.info" || exit 1
    fi
    chmod 0755 "$h/.pending" && chmod 0644 "$h/.pending/"* || exit 1
    # Fixed slot names bound both completed and interrupted rotations. No copy
    # grows with runtime; never read a FIFO, device, directory or symlink as a log.
    rm -rf "$h/3" || exit 1
    [ ! -d "$h/2" ] || mv "$h/2" "$h/3" || exit 1
    [ ! -d "$h/1" ] || mv "$h/1" "$h/2" || exit 1
    mv "$h/.pending" "$h/1" || exit 1
    history_index || exit 1
  )
}

history_begin() {
  ROTATE_LOGS=0; HISTORY_RECORD=0
  local helper=${DIRECT_HELPER:-/system/bin/andr36oid-direct}
  if [ -x "$helper" ]; then
    if HISTORY_START=$(timeout -k 1 2 "$helper" history-begin "$STATE" 2>/dev/null); then
      ROTATE_LOGS=1; HISTORY_RECORD=1
    else
      log 'history snapshot unavailable; preserving active logs in append mode'
    fi
    return 0
  fi
  if history_archive 2>/dev/null; then
    ROTATE_LOGS=1
    HISTORY_START=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    if printf 'start=%s\nend=unknown\nresult=interrupted\n' "$HISTORY_START" > "$STATE/session.history.tmp" &&
       chmod 0644 "$STATE/session.history.tmp" && mv -f "$STATE/session.history.tmp" "$STATE/session.history"; then
      HISTORY_RECORD=1
    fi
  else
    log 'history snapshot unavailable; preserving active logs in append mode'
  fi
  return 0
}

history_finish() {
  [ "${HISTORY_RECORD:-0}" = 1 ] || return 0
  printf 'start=%s\nend=%s\nresult=rc:%s\n' "$HISTORY_START" \
    "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$1" > "$STATE/session.history.tmp" &&
    chmod 0644 "$STATE/session.history.tmp" && mv -f "$STATE/session.history.tmp" "$STATE/session.history"
  return 0
}

# FIFO + a separately waited tee preserves the payload exit code (a shell
# pipeline would report tee's status). Preparation, init, descendants and cleanup
# all use the same stream; the app may open/tail boot.log as soon as running=1.
start_live_log() {
  chmod 0755 "$STATE"
  if [ "${ROTATE_LOGS:-1}" = 1 ]; then
    : > "$STATE/boot.log"
    : > "$SESSION_OUT"
  fi
  touch "$STATE/boot.log" "$SESSION_OUT"
  chmod 0644 "$STATE/boot.log" "$SESSION_OUT"
  rm -f "$STATE/session.fifo"
  mkfifo -m 0600 "$STATE/session.fifo" || return 1
  tee -a "$STATE/boot.log" < "$STATE/session.fifo" >> "$SESSION_OUT" & TEE_PID=$!
  exec 3>&1 4>&2
  exec > "$STATE/session.fifo" 2>&1
  LIVE_LOG=1
}

direct_complete_power_request() {
  local request=$1
  case "$request" in shutdown|reboot) :;; *) return 0;; esac
  rm -f "$STATE/direct.power"
  if [ "$CLEANUP_FAILED" = 0 ] && setprop sys.powerctl "$request"; then return 0; fi
  # An explicit choice does not authorize a dark console if cleanup or init's
  # final request failed. Keep the journal for repair and open Android anyway.
  FORCE_SHUTDOWN=0
  DIRECT_EXIT_POWER=
  direct_dirty session_cleanup
  boot_exit_destination android
  # restore_android already tried this via stop_session_workers, even on a
  # Power off path. Retry failures before releasing the framework gate so it
  # cannot adopt the direct worker's supplicant/DHCP handles.
  stop_direct_network || log 'power return: native Wi-Fi cleanup incomplete'
  restore_android_network || log 'power return: Android network reset incomplete'
  start_return_splash || :
  direct_open_android
  # Amend the same attempt, after opening Android, rather than leaving its
  # earlier planned Power off destination in What happened.
  attempt_call note cleanup_incomplete
  attempt_call end completed android fallback boot.log
}

finish_session() {
  # A worker that TERM ends passes it on to this whole group (mksh). It must not end the restore.
  trap : INT TERM HUP
  local rc="$1"
  trap - EXIT
  local direct_power=
  if [ "${A36_DIRECT_BOOT:-0}" = 1 ]; then
    # A stale file or failed menu must never turn a recovery into power-off.
    # Only this live broker's explicit confirmed action authorizes it.
    direct_power=${DIRECT_EXIT_POWER:-}
    case "$direct_power" in shutdown|reboot) FORCE_SHUTDOWN=1 ;; *) direct_power= ;; esac
  fi
  attempt_finish "$rc"
  command -v boot_autostart_end >/dev/null && boot_autostart_end "$rc"
  setprop sys.andr36oid.subsystem.provisioning "" 2>/dev/null
  restore_android
  if [ "$CLEANUP_FAILED" = 0 ]; then : > "$STATE/session.restore-complete"; fi
  [ "$CLEANUP_FAILED" = 0 ] || rc=1
  # Any session that reached a running frontend (ES, a port, PortMaster or a tool)
  # may have installed or removed ports via PortMaster - now reachable from the ES
  # Tools menu too - so refresh Daijishou's Ports library; the reconcile is a no-op
  # when unchanged. Scoped to PORTS_MAYBE_CHANGED so an early mount failure, a
  # RetroArch-core launch or a setup-only run does not trigger spurious churn.
  if [ "${PORTS_MAYBE_CHANGED:-0}" = 1 ]; then
    setprop sys.andr36oid.ports_changed 1 2>/dev/null
    setprop sys.andr36oid.subsystem_changed 1 2>/dev/null
  fi
  : > "$STATE/subsystem.clean"
  # KILL: with TERM the guardian took this process along, and init had everything restored a second time.
  [ -n "${GUARD:-}" ] && kill -KILL "$GUARD" 2>/dev/null
  log "session ended rc=$rc"
  log "teardown: final bookkeeping begins"
  if [ "${LIVE_LOG:-0}" = 1 ]; then
    LIVE_LOG=0
    if [ -e /proc/self/fd/3 ] && [ -e /proc/self/fd/4 ]; then
      exec 1>&3 2>&4 3>&- 4>&-
    else
      log "teardown: saved log descriptors missing; finishing with file log only"
      exec >/dev/null 2>&1 3>&- 4>&-
    fi
    # Bound the log drain. A guest stuck in D-state can keep session.fifo open
    # past kill_subsystem; an unbounded wait here would hang finish_session
    # forever, leaving session.lock and the operation flock held and refusing
    # ALL future subsystem launches until reboot. Android is already restored
    # by this point and the log is best-effort, so cap the wait.
    # Poll instead of a "( sleep 5; kill ) &" watchdog: mksh's wait for that killed
    # subshell still sat out its sleep, so every return held the storage lock 5 s
    # longer and vold's card release waited behind it (R36XX 2026-12-21).
    _tee_wait=0
    while kill -0 "$TEE_PID" 2>/dev/null && [ "$_tee_wait" -lt 50 ]; do
      sleep 0.1; _tee_wait=$((_tee_wait + 1))
    done
    kill "$TEE_PID" 2>/dev/null
    wait "$TEE_PID" 2>/dev/null
  fi
  log "teardown: logger drained"
  setprop sys.andr36oid.subsystem.boot_pending "" 2>/dev/null
  # am waits for an ordered receiver. Bound this cosmetic Settings refresh so
  # it cannot retain a completed session while Android is busy drawing home.
  phase return-settings update_settings_entry org.andr36oid.syncsettings
  [ "${BOOT_WARNING_CLEARED:-0}" != 1 ] || boot_notify_state || :
  log "teardown: settings refresh submitted"
  if [ "$CLEANUP_FAILED" = 0 ] && [ "${PARKED_STAGE:-0}" != 1 ]; then
    rm -f "$STATE/session.loop" "$STATE/session.mounts"
  fi
  if [ "$CLEANUP_FAILED" = 0 ]; then
    if ! rm -f "$STATE/session.network-restored" "$STATE/session.runner" "$STATE/session.runner.tmp" "$STATE/session.console" "$STATE/session.console.tmp" "$STATE/session.direct-network" "$STATE/session.direct-network.tmp" "$STATE/session.handoff" "$STATE/session.fifo" "$STATE/session.lock/pid" "$STATE/session.lock/boot_id" "$STATE/session.lock/start_time" "$STATE/session.lock/power-return-deadline" ||
       ! rmdir "$STATE/session.lock" 2>/dev/null; then log "teardown: retained lock entries: $(ls -A "$STATE/session.lock" 2>/dev/null)"; CLEANUP_FAILED=1; rc=1; fi
  fi
  if [ "$CLEANUP_FAILED" = 0 ]; then
    setprop sys.andr36oid.subsystem.session ended 2>/dev/null
  else
    setprop sys.andr36oid.subsystem.session cleanup_failed 2>/dev/null
  fi
  # Restoration and operation status must succeed even if history storage fails.
  log "teardown: session status published; history finishing"
  history_finish "$rc" 2>/dev/null || :
  operation_done "$rc"
  release_operation
  container_session_release
  [ -z "$direct_power" ] || direct_complete_power_request "$direct_power"
  if [ "$CLEANUP_FAILED" != 0 ] && [ "$DID_HANDOFF" = 1 ] && [ -z "$direct_power" ]; then
    rescue_failed_return "$$"
  fi
  exit "$rc"
}

# A return whose cleanup failed leaves Android stopped behind the boot animation,
# with the guardian gone: only holding the power button helped. Try the recovery
# once more ($1: the broker's PID; without it the caller just did), then restart
# the console cleanly. The retry needs the operation lock to be free.
framework_stopped() {
  [ "${A36_DIRECT_BOOT:-0}" != 1 ] && [ "${FORCE_SHUTDOWN:-0}" != 1 ] || return 1
  case "$(getprop sys.powerctl)" in reboot|reboot,*|shutdown|shutdown,*) return 1;; esac
  [ "$(getprop init.svc.zygote)" != running ]
}
rescue_failed_return() {
  framework_stopped || return 0
  if [ -n "${1:-}" ]; then
    log "return: cleanup failed and Android is stopped; trying the recovery once more"
    A36_STATE="$STATE" A36_ROOT="$ROOT" timeout -k 5 90 /system/bin/sh "$0" recover "$1" </dev/null >> "$LOG" 2>&1 || :
    framework_stopped || return 0
  fi
  # Another recovery may be about to start it.
  local wait=0
  while [ "$wait" -lt 20 ]; do sleep 1; wait=$((wait+1)); framework_stopped || return 0; done
  log "return: Android still stopped; restarting the console"
  setprop sys.powerctl reboot
}

# --- guardian: restore Android if we die without cleaning up ------------------
arm_guardian() {
  rm -f "$STATE/subsystem.clean"
  local me
  me=$$
  (
    while kill -0 "$me" 2>/dev/null; do sleep 1; done
    [ -f "$STATE/subsystem.clean" ] && exit 0
    sleep "$GUARD_GRACE"; [ -f "$STATE/subsystem.clean" ] && exit 0
    echo "GUARDIAN restore $(cut -d. -f1 /proc/uptime)s"
    A36_STATE="$STATE" A36_ROOT="$ROOT" /system/bin/sh "$0" recover "$me"
    [ ! -f "$STATE/session.lock/pid" ] || [ "$(cat "$STATE/session.lock/pid")" != "$me" ] || rescue_failed_return "$me"
  ) </dev/null >> "$LOG" 2>&1 & GUARD=$!
}

# The raw fbdev allocation is not automatically bound to a scanned-out plane.
# The accepted default enables ordinary kernel fbdev KMS restore/unblank, only after
# the old DRM master has released. No KD_TEXT force, retained userspace master,
# new FB allocation, or stale CRTC restore is used.
scanout_splash_enabled() {
  local enabled
  enabled=$(getprop persist.andr36oid.subsystem.kms_splash)
  [ "${enabled:-1}" = 1 ]
}
show_splash() {
  [ "${1:-}" != return ] || [ "${RETURN_SPLASH_OK:-0}" != 1 ] || return 0
  [ -f "$SPLASH" ] && [ -c "$FB" ] || return 0
  local rotation rc brightness_file label descriptor
  label='Starting Android'
  if [ "${1:-}" != return ] && [ "${A36_RETURN_SPLASH:-0}" != 1 ]; then
    descriptor=$(container_descriptor "${FAMILY:-}") || descriptor=
    label="Starting $(boot_container_label "$descriptor")"
  fi
  brightness_file="$STATE/session.live-brightness"
  [ -s "$brightness_file" ] || brightness_file="$STATE/session.brightness"
  rotation=$(getprop ro.surface_flinger.primary_display_orientation)
  case "$rotation" in
    ORIENTATION_90) rotation=90;; ORIENTATION_180) rotation=180;; ORIENTATION_270) rotation=270;;
    ORIENTATION_0) rotation=0;; *) rotation=$(getprop ro.sf.hwrotation);;
  esac
  if scanout_splash_enabled; then
    if [ "${1:-}" = wait ]; then
      export A36_LOADING_LABEL="$label"
      exec "$GUEST" --bounded-exec 11 --isolated "$GUEST" --splash-scanout \
        "$SPLASH" "$FB" "$rotation" /dev/dri/card0 "${2:-0}" "$brightness_file"
    fi
    A36_LOADING_LABEL="$label" display_exec 3 "$GUEST" --splash-scanout "$SPLASH" "$FB" "$rotation" /dev/dri/card0 "${2:-0}" "$brightness_file" >> "$LOG" 2>&1
    rc=$?
    [ "$rc" = 0 ] || log "splash: KMS scanout not verified (busy owner or unavailable fbdev restore)"
    return "$rc"
  fi
  if A36_LOADING_LABEL="$label" display_exec 3 "$GUEST" --splash "$SPLASH" "$FB" "$rotation" >> "$LOG" 2>&1; then
    return 0
  else rc=$?; fi
  log "splash: framebuffer memory rendering unavailable"
  [ "$rc" != 124 ] || return "$rc"
}
start_return_splash() {
  RETURN_SPLASH_PID=; RETURN_SPLASH_OK=0
  scanout_splash_enabled || return 0
  # Arm before audio/worker/loop/network cleanup. Activate as soon as ES drops
  # master, rather than leaving an empty CRTC until the later bootanim frame.
  ( trap - EXIT HUP INT TERM
    exec </dev/null >> "$LOG" 2>&1 3>&- 4>&- 6<&- 7>&- 9>&-
    A36_RETURN_SPLASH=1 show_splash wait 10000
  ) &
  RETURN_SPLASH_PID=$!
  log "splash: return gap armed pid=$RETURN_SPLASH_PID"
}
finish_return_splash() {
  [ -n "${RETURN_SPLASH_PID:-}" ] || return 0
  # Reap our own bounded helper before composer starts. It normally completes
  # while earlier cleanup runs; never retain a master/worker into Android.
  if kill -0 "$RETURN_SPLASH_PID" 2>/dev/null; then
    kill -TERM "$RETURN_SPLASH_PID" 2>/dev/null || :
  fi
  if wait "$RETURN_SPLASH_PID" 2>/dev/null; then RETURN_SPLASH_OK=1; fi
  RETURN_SPLASH_PID=
  return 0
}

# Require init's terminal state; "stopping" precedes process exit.
wait_service_stopped() {
  local service="$1" state tries=0
  while :; do
    state=$(getprop "init.svc.$service")
    case "$state" in
      stopped) return 0 ;;
      '') [ "${2:-required}" = optional ] && return 0 ;;
    esac
    [ "$tries" -lt 100 ] || { log "service did not stop: $service ($state)"; return 1; }
    sleep 0.1; tries=$((tries+1))
  done
}
wait_service_running() {
  local service state tries=0
  service=$1
  while :; do
    state=$(getprop "init.svc.$service")
    [ "$state" != running ] || return 0
    [ "$tries" -lt 100 ] || { log "service did not start: $service ($state)"; return 1; }
    sleep 0.1; tries=$((tries+1))
  done
}
display_exec() {
  local seconds=$1
  shift
  # A killed task in a DRM ioctl can remain in D state. The monitor returns
  # without reaping it, and the task must not retain the broker storage locks.
  "$GUEST" --bounded-exec "$seconds" --isolated "$@" 6<&- 7>&- 9>&-
}

stop_android_graphics() {
  stop surfaceflinger || return 1
  wait_service_stopped surfaceflinger || return 1
  setprop ctl.stop "$HWC" || return 1
  wait_service_stopped "$HWC" || return 1
}

stop_android_display() {
  stop_android_graphics || return 1
  # SET_MASTER succeeds only when the old DRM owner has released card0. The
  # probe closes its descriptor before the guest or gamma restore opens card0.
  # SurfaceFlinger/hwcomposer can report "stopped" to init a moment before the
  # kernel actually drops their card0 master handle, especially on a second
  # handoff after a prior session. A single immediate check then races and the
  # handoff is wrongly refused (back to Android at once). Poll briefly instead.
  local tries=0 rc
  while :; do
    if display_exec 1 "$GUEST" --check-drm; then return 0; else rc=$?; fi
    case "$rc" in
      1) : ;;
      *) log "DRM probe could not finish (rc=$rc); refusing display admission"; return 1 ;;
    esac
    tries=$((tries+1))
    [ "$tries" -lt 30 ] || { log "DRM master still held after 3s; refusing display admission"; return 1; }
    sleep 0.1
  done
}

wait_android_display() {
  local tries=0 probe="$STATE/android-display.probe"
  # Init's "running" only means the process was spawned. The full SF dump
  # includes a main-thread request and emits Offscreen Layers only afterwards.
  while [ "$(getprop init.svc.surfaceflinger)" != running ]; do
    [ "$tries" -lt 25 ] || return 1
    tries=$((tries+1))
    sleep 0.1
  done
  tries=0
  while [ "$tries" -lt 3 ]; do
    if [ "$(getprop init.svc.surfaceflinger)" = running ] &&
       display_exec 3 dumpsys -t 2 SurfaceFlinger > "$probe" 2>/dev/null &&
       grep -qx 'Offscreen Layers:' "$probe"; then
      rm -f "$probe"
      return 0
    fi
    tries=$((tries+1))
    sleep 0.2
  done
  rm -f "$probe"
  return 1
}

recover_android_display() {
  # A repeated recovery must leave an already-running WindowManager in charge.
  [ "$(getprop init.svc.zygote)" = stopped ] || return 1
  log "Android display stalled; restarting SurfaceFlinger and composer"
  stop_android_graphics || return 1
  setprop ctl.start "$HWC" && setprop ctl.start surfaceflinger &&
    setprop ctl.start bootanim && wait_android_display
}

# --- the handoff --------------------------------------------------------------
handoff() {
  if [ "${A36_DIRECT_BOOT:-0}" = 1 ]; then
    # Direct mode never takes display/audio/input away from a running framework.
    # The active-display admission already proved a kernel scanout exists.
    [ "$(prop direct_cover_drawn)" = 1 ] || show_splash
    return $?
  fi
  cpu_transition_begin entry
  printf 'pending\n' > "$STATE/session.handoff" || return 1
  local service state
  # Wi-Fi/adbd must remain reachable throughout the guest session. The guest
  # shares Android's namespace and needs no exclusive network ownership: keep
  # netd, wificond, supplicant, the Wi-Fi HAL and adbd alive. The netd reset on
  # EXIT is for the replacement ConnectivityService, not guest admission.
  # With system_server gone nothing holds a wake lock, so Android's suspend
  # service (autosuspend, enabled since the first screen-off of this boot)
  # would put the SoC back to sleep right after every wake. Hold a kernel wake
  # lock for the session; the broker's own sleep writes /sys/power/state
  # directly and is not blocked by it.
  if ! { printf 'andr36oid-subsystem\n' > "${A36_POWER_DIR:-/sys/power}/wake_lock"; } 2>/dev/null; then
    log "could not take session wake lock; refusing framework handoff"
    rm -f "$STATE/session.handoff"
    return 1
  fi
  DID_HANDOFF=1; ATTEMPT_HANDED_OFF=1
  log "stop framework (keep Android Wi-Fi, netd/wificond and adbd)"
  for service in zygote zygote_secondary audioserver iorapd joyMouse; do
    state=$(getprop "init.svc.$service")
    case "$state" in ''|stopped) ;; *) stop "$service" || return 1 ;; esac
  done
  # Optional services may not be defined on every product. If present, wait
  # through stopping/restarting as well as running, especially for input/audio.
  for service in zygote zygote_secondary audioserver iorapd joyMouse; do
    wait_service_stopped "$service" optional || return 1
  done
  stop_android_display || return 1
  setprop service.bootanim.exit 1 || return 1
  setprop ctl.stop bootanim || return 1
  wait_service_stopped bootanim optional || return 1
  local splash_rc=0
  show_splash || splash_rc=$?
  if [ "$splash_rc" = 124 ]; then
    log "handoff splash stalled; returning to Android"
    return 1
  fi
  case "$(getprop ro.andr36oid.channel)" in release|'') : ;; *) start adbd 2>/dev/null ;; esac
  return 0
}


prepare_network() {
  local dns="" p snapshot d unit path helper
  helper=${GUEST:-/system/bin/andr36oid-guest}
  if [ "${A36_DIRECT_BOOT:-0}" = 1 ]; then
    # DHCP updates this same inode asynchronously; the guest sees DNS become
    # available without waiting for association during its startup.
    mkdir -p "$DIRECT_STATE" || return 1
    [ -f "$DIRECT_STATE/resolv.conf" ] || : > "$DIRECT_STATE/resolv.conf"
    chmod 0644 "$DIRECT_STATE/resolv.conf" || return 1
    local direct_resolv
    direct_resolv=$(root_path "$ROOT" /etc/resolv.conf) || return 1
    mkdir -p "${direct_resolv%/*}" && touch "$direct_resolv" || return 1
    bind_mount "$DIRECT_STATE/resolv.conf" "$direct_resolv" || return 1
    # Continue below only for native network-unit masks, with no Binder query.
  else
  # The chroot shares Android's network namespace, interfaces and policy routes.
  # Keep Android's existing routes at entry and the guest network managers off.
  # glibc cannot use bionic's netd resolver, so snapshot Android's default-link
  # DNS into a real resolv.conf, replacing systemd-resolved's dangling stub link.
  # Overlay unit masks and temporary init-script binds keep the existing Android
  # connection in charge, including when booting a generic rootfs's own init.
  if [ -x "${DIRECT_HELPER:-/system/bin/andr36oid-direct}" ]; then
    timeout -k 1 2 "${DIRECT_HELPER:-/system/bin/andr36oid-direct}" dns-snapshot > "$STATE/resolv.conf" || return 1
  else
    # Legacy environments can still use an existing host snapshot.
    : > "$STATE/resolv.conf"
    for p in /etc/resolv.conf /system/etc/resolv.conf; do
      [ -f "$p" ] || continue
      awk '$1=="nameserver" && $2 !~ /^(127\.|::1$)/ {print "nameserver " $2}' "$p" > "$STATE/resolv.conf"
      [ -s "$STATE/resolv.conf" ] && break
    done
    printf 'options timeout:2 attempts:2\n' >> "$STATE/resolv.conf"
  fi
  chmod 0644 "$STATE/resolv.conf"
  [ "${WARM_STAGE:-0}" != 1 ] || { log "network: warm DNS refreshed"; return 0; }
  mkdir -p "$ROOT/etc"
  [ -L "$ROOT/etc/resolv.conf" ] && rm -f "$ROOT/etc/resolv.conf"
  : > "$ROOT/etc/resolv.conf"
  bind_mount "$STATE/resolv.conf" "$ROOT/etc/resolv.conf" || return 1
  fi
  [ -L "$ROOT/etc/hosts" ] && rm -f "$ROOT/etc/hosts"
  touch "$ROOT/etc/hosts"
  if ! awk '$1=="127.0.0.1" {f=1} END {exit !f}' "$ROOT/etc/hosts"; then
    printf '127.0.0.1 localhost\n' >> "$ROOT/etc/hosts"
  fi
  if ! awk '$1=="::1" {f=1} END {exit !f}' "$ROOT/etc/hosts"; then
    printf '::1 localhost ip6-localhost\n' >> "$ROOT/etc/hosts"
  fi
  chmod 0644 "$ROOT/etc/hosts"
  mkdir -p "$ROOT/run/systemd/system" "$ROOT/etc/systemd/system"
  if [ -x "$helper" ] && "$helper" --network-masks "$ROOT" 2>/dev/null; then :
  else
  for unit in NetworkManager NetworkManager-wait-online systemd-networkd systemd-networkd-wait-online systemd-resolved networking dhcpcd dhcpcd@ wpa_supplicant wpa_supplicant@ iwd connman; do
    ln -sf /dev/null "$ROOT/run/systemd/system/$unit.service"
    # /etc takes precedence over /run (including enabled custom unit files).
    ln -sf /dev/null "$ROOT/etc/systemd/system/$unit.service"
  done
  fi
  printf '#!/bin/sh\n# Android owns networking in this shared namespace.\nexit 0\n' > "$STATE/network-disabled"
  chmod 0755 "$STATE/network-disabled"
  for path in /etc/init.d/networking /etc/init.d/network /etc/init.d/NetworkManager /etc/init.d/dhcpcd /etc/init.d/wpa_supplicant /etc/init.d/connman; do
    [ -f "$ROOT$path" ] && bind_mount "$STATE/network-disabled" "$ROOT$path"
  done
  if [ "${A36_DIRECT_BOOT:-0}" = 1 ]; then log 'network: native Wi-Fi/DNS worker runs independently of guest startup'
  else log "network: Android interfaces/routes retained; DNS $(cat "$STATE/resolv.conf")"; fi
}

# dArkOSen's EmulationStation is started by systemd as the "ark" user with a prepared
# session (udev perms on the input/DRM nodes, an XDG runtime dir, gptokeyb for menu
# control). Running the bare ES binary as root skips all of that and renders black.
# prep_darkos_env makes the nodes dArkOS expects world-usable from inside the chroot;
# it is cheap and harmless to repeat, and both session modes below rely on it.
# The games card is bound into the container from Android's vold mount, which is
# mode 0770 owned root:media_rw (gid 1023); the input devices are 0660 root:input
# (gid 1004). ark (uid 1000) is in neither Android group, so ES would see an empty
# /roms and a port that reads /dev/input/event* directly (Kodi) would get no input.
# Those Android gids mean nothing by NAME inside dArkOS, but the kernel checks the
# NUMERIC gid, so adding ark to groups with those gids grants access. systemd reads
# User=ark's groups from /etc/group when it starts ES, so this must run before boot.
grant_storage_groups() {
  local grp="$ROOT/etc/group" gid helper="${GUEST:-/system/bin/andr36oid-guest}" rc
  [ -f "$grp" ] || return 0
  if [ -x "$helper" ]; then
    if "$helper" --storage-groups "$ROOT"; then return 0
    else rc=$?; [ "$rc" = 2 ] || return "$rc"; fi
  fi
  for gid in 1023 1015 1004 1005 3003 3004 9997; do   # storage, input, audio, inet, net_raw, everybody
    if awk -F: -v g="$gid" '$3==g{f=1} END{exit !f}' "$grp"; then
      # a group already owns this gid: add ark to it if absent
      awk -F: -v g="$gid" 'BEGIN{OFS=":"}
        $3==g && $4 !~ /(^|,)ark(,|$)/ { $4 = ($4=="" ? "ark" : $4",ark") }
        {print}' "$grp" > "$grp.a36" && cat "$grp.a36" > "$grp" && rm -f "$grp.a36"
    else
      echo "a36hw$gid:x:$gid:ark" >> "$grp"
    fi
  done
}

prepare_guest_audio() {
  local audio_rate audio_buffer audio_home audio_system audio_user audio_backup audio_tmp audio_card=${AUDIO_CARD:-0}
  case "$audio_card" in [0-9]|[1-3][0-9]) ;; *) audio_card=0 ;; esac
  audio_home=$(root_path "$ROOT" /home/ark) || return 1
  [ -d "$audio_home" ] || return 0
  audio_user=$(root_path "$ROOT" /home/ark/.asoundrc) || return 1
  audio_system=$(root_path "$ROOT" /etc/asound.conf) || return 1
  audio_backup=$(root_path "$ROOT" /home/ark/.asoundrc.andr36oid-original) || return 1
  mkdir -p "${audio_system%/*}" "${audio_user%/*}" "${audio_backup%/*}" || return 1
  # Resolve absolute links inside the guest, and save the original before
  # writing: the system and user paths can point to the very same file.
  if [ -f "$audio_user" ] && [ ! -e "$audio_backup" ]; then
    cp -p "$audio_user" "$audio_backup" || return 1
  fi
  audio_rate=$(getprop persist.andr36oid.subsystem.rate)
  audio_buffer=$(getprop persist.andr36oid.subsystem.buffer)
  case "$audio_rate" in 44100|48000) ;; *) audio_rate=44100;; esac
  case "$audio_buffer" in 2048|4096|8192) ;; *) audio_buffer=4096;; esac
  audio_tmp=$(mktemp "${audio_system%/*}/.a36-asound.XXXXXX") || return 1
  if ! cat > "$audio_tmp" <<EOF
pcm.!default {
    type plug
    slave.pcm "dmixer"
}
pcm.dmixer {
    type dmix
    ipc_key 1024
    ipc_perm 0666
    slave { pcm "hw:$audio_card,0" period_time 0 period_size 1024 buffer_size $audio_buffer rate $audio_rate }
    bindings { 0 0 1 1 }
}
ctl.!default { type hw card 0 }
EOF
  then rm -f "$audio_tmp"; return 1; fi
  chmod 0644 "$audio_tmp" && mv -f "$audio_tmp" "$audio_system" || { rm -f "$audio_tmp"; return 1; }
  if [ "$audio_system" != "$audio_user" ] && [ ! "$audio_system" -ef "$audio_user" ]; then
    cp "$audio_system" "$audio_user" || return 1
  fi
  chmod 0644 "$audio_system" "$audio_user"
}
# ArkOS and ArkOS4Clone carry two Mali GLES builds: the r13p0 one in
# /usr/local/lib/aarch64-linux-gnu, which talks to this kernel's Mali driver and
# wins through ld.so.conf, and an old r6p0 one that /usr/lib's libEGL/libGLESv2/
# libmali links point at. r6p0 speaks the pre-r10 driver interface this kernel
# does not have, so anything that reaches it directly (LD_LIBRARY_PATH, a full
# path) fails. Put the guest's own r13p0 file over it for the session. Images
# without the r6p0 file (the dArkOS family) are left alone.
bind_guest_mali() {
  case "$(container_system "${RECORD:-}" "${SOURCE##*/}")" in arkos|arkos4clone) :;; *) return 0;; esac
  local old="$ROOT/usr/lib/aarch64-linux-gnu/libmali-bifrost-g31-rxp0-wayland-gbm.so"
  local new="$ROOT/usr/local/lib/aarch64-linux-gnu/libmali-bifrost-g31-rxp0-gbm.so"
  [ -f "$old" ] && [ ! -L "$old" ] && [ -f "$new" ] && [ ! -L "$new" ] || return 0
  bind_mount "$new" "$old" || { log "could not bind the r13p0 Mali library over r6p0"; return 1; }
  log "bound the guest's r13p0 Mali library over its r6p0 copy"
}

prep_darkos_env() {
  local n
  # The native supervisor snapshots existing Android/APEX/rootfs loops and
  # creates ONLY free loop nodes in this session's private /dev before exec.
  set --
  if [ "$HANDOFF" = 1 ]; then
    [ ! -e "$ROOT/dev/uinput" ] || set -- "$@" "$ROOT/dev/uinput"
    for n in "$ROOT"/dev/dri/card0 "$ROOT"/dev/dri/renderD128 "$ROOT"/dev/mali0; do [ ! -e "$n" ] || set -- "$@" "$n"; done
  fi
  for n in "$ROOT"/dev/snd/*; do [ ! -e "$n" ] || set -- "$@" "$n"; done
  # Raw input nodes for ports that read evdev directly (ES itself goes through ogage's
  # uinput device above, but Kodi and some ports open /dev/input/event* themselves).
  for n in "$ROOT"/dev/input/event* "$ROOT"/dev/input/js*; do [ ! -e "$n" ] || set -- "$@" "$n"; done
  [ "$#" = 0 ] || chmod 0666 "$@" 2>/dev/null
  bind_guest_mali || return 1
  grant_storage_groups
  mkdir -p "$ROOT/run/user/0" "$ROOT/run/user/1000" 2>/dev/null
  chmod 0700 "$ROOT/run/user/0" "$ROOT/run/user/1000" 2>/dev/null
  chown 1000:1000 "$ROOT/run/user/1000" 2>/dev/null   # ark
  # Standard dmix container prerequisites: private tmpfs /dev/shm (bind_core),
  # sticky /tmp and ALSA runtime/lock/state directories writable by ark and root.
  # SysV IPC, SELinux, kernel.sem and seccomp were already ruled out on hardware.
  # TODO(hardware): strace -f -e semget,semctl,semop,openat inside the container
  # to confirm the actual failing dmix semaphore call and its errno/ownership.
  # Use chroot for /var paths: many rootfs images use absolute /var/run symlinks.
  if root_file "$ROOT" /bin/sh; then
    "$GUEST" "$ROOT" generic quiet -- /bin/sh -c '
    export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    mkdir -p /tmp/alsa /run/alsa /run/lock/alsa /var/lib/alsa /var/cache/alsa
    chmod 1777 /tmp /tmp/alsa /dev/shm /run/alsa /run/lock /run/lock/alsa /var/lib/alsa /var/cache/alsa
    for state in /var/lib/alsa/asound.state /var/lib/alsa/asound.state.lock; do
      [ ! -f "$state" ] || chmod 0666 "$state"
    done
    exit 0
    ' || return 1
  else
    # A minimal image may contain only a static init; do not require a shell
    # merely for preparing its ALSA directories.
    local dir
    for dir in /run/alsa /run/lock/alsa /var/lib/alsa /var/cache/alsa; do
      dir=$(root_path "$ROOT" "$dir") || return 1
      mkdir -p "$dir" && chmod 1777 "$dir" || return 1
    done
  fi
  # Mix playback streams in dmix and expose the codec's hardware controls.
  prepare_guest_audio || return 1
  if [ "$HANDOFF" = 1 ]; then
    [ -e "$ROOT/dev/tty1" ] || ln -sf tty0 "$ROOT/dev/tty1" 2>/dev/null
  fi
  return 0
}

# The dArkOS session/setup units we bring up under systemd. These configure the device
# the way dArkOS expects (CPU/GPU/RAM governors, screen gamma, audio routing, battery
# LED, the WiFi/BT status daemon the ES header reads, the Fn-button watcher), plus the
# controller daemon (ogage) and EmulationStation itself. Deliberately NOT included:
#   - firstboot.service: it only runs /boot/expandtoexfat.sh, dArkOS's SD-card grow /
#     exFAT-format step. There is no card to expand in our loop-mounted container, so it
#     is inapplicable (not session setup). ES's "After=firstboot" is likewise moot here.
#   - NetworkManager/wpa_supplicant/networking/wifi_monitor: Android owns the
#     shared network namespace; prepare_network supplies DNS and masks managers.
#     es-status-daemon stays to report the existing connection.
#   - console-setup: RequiresMountsFor=/usr + tty keymap, irrelevant to the GUI session.
SESSION_UNITS="351mp.service cpu-governor.service dmc-governor.service gpu-freq.service \
gamma-persist.service batt_led.service batteryplus.service fix-power-led.service \
rotate-boot-logo.service es-status-daemon.service fn-menu-watcher.service \
audiopath.service audiostate.service ogage.service emulationstation.service"

# Install a minimal session target + per-unit drop-ins into the (writable overlay) rootfs.
# dArkOS's units were written for a full systemd boot: the governors Require
# systemd-udev-settle, several order After local-fs.target / multi-user.target /
# network.target, console-setup RequiresMountsFor=/usr. Pulling any of that reconstructs
# dArkOS's whole boot inside the container, where sysinit.target hangs (ldconfig /
# local-fs / the /etc,/var overlay mounts) and the container udevd fights Android's
# ueventd over the shared uevent socket. So each unit gets EVERY dependency directive
# reset (DefaultDependencies=no + empty After/Requires/Wants/...): the ExecStart scripts
# themselves only write a sysfs value or start a daemon and need none of that ordering.
# We re-add just the one ordering that matters - ogage after ES - and boot this target
# directly, so the allowlisted units are the only thing that runs.
session_unit_exists() {
  local unit="$1" path resolved
  for path in /etc/systemd/system /usr/lib/systemd/system /lib/systemd/system; do
    resolved=$(root_path "$ROOT" "$path/$unit") || return 1
    [ ! -f "$resolved" ] || return 0
  done
  return 1
}
install_session_units() {
  local d u source units="$SESSION_UNITS" controller=ogage.service
  case "$(container_system "${RECORD:-}" "${SOURCE:-}")" in arkos|arkos4clone)
    if session_unit_exists oga_events.service && ! session_unit_exists ogage.service; then
      units="${units%ogage.service*}oga_events.service${units#*ogage.service}"
      controller=oga_events.service
    fi;;
  esac
  mkdir -p "$ROOT/etc/systemd/system"
  { echo "[Unit]"; echo "Description=andr36oid subsystem session"
    echo "DefaultDependencies=no"; echo "Wants=$units"; } \
    > "$ROOT/etc/systemd/system/andr36oid-session.target"
  for u in $units; do
    d="$ROOT/etc/systemd/system/$u.d"; mkdir -p "$d"
    printf '[Unit]\nDefaultDependencies=no\nAfter=\nBefore=\nRequires=\nRequisite=\nWants=\nBindsTo=\nPartOf=\nConflicts=\nRequiresMountsFor=\n' > "$d/00-detach.conf"
  done
  # ArkOS calls the same controller daemon oga_events.service.
  for u in "$controller"; do
    printf '[Unit]\nAfter=emulationstation.service\n' > "$ROOT/etc/systemd/system/$u.d/10-order.conf"
  done
  for u in audiopath.service audiostate.service "$controller"; do
    printf '[Unit]\nConditionPathExists=/run/.a36-handoff\nConditionPathExists=!/run/.a36-muted\n' \
      > "$ROOT/etc/systemd/system/$u.d/20-audio-policy.conf"
  done
  for u in audiopath.service audiostate.service; do
    printf 'ConditionPathExists=!/run/.a36-host-audio\n' >> "$ROOT/etc/systemd/system/$u.d/20-audio-policy.conf"
  done
  for u in "$controller"; do
    printf '[Service]\nEnvironment=PATH=/run/andr36oid-audio-bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\n' \
      > "$ROOT/etc/systemd/system/$u.d/30-host-route.conf"
  done
  # 351mp also restores Playback Path, alongside unrelated LED/brightness work.
  # Keep the LED commands and suppress the standalone brightness/route resets
  # when this handoff has supplied Android's levels.
  mkdir -p "$ROOT/usr/local/libexec" || return 1
  cat > "$ROOT/usr/local/libexec/a36-session-fixvolume" <<'AUDIO' || return 1
#!/bin/sh
[ -f /run/.a36-handoff ] && [ ! -f /run/.a36-muted ] || exit 0
[ ! -f /run/.a36-host-audio ] || exit 0
exec /usr/local/bin/fixvolume.sh "$@"
AUDIO
  cat > "$ROOT/usr/local/libexec/a36-session-checkbright" <<'LIGHT' || return 1
#!/bin/sh
[ ! -f /run/.a36-host-levels ] || exit 0
exec /usr/local/bin/checkbrightonboot "$@"
LIGHT
  chmod 0755 "$ROOT/usr/local/libexec/a36-session-fixvolume" "$ROOT/usr/local/libexec/a36-session-checkbright" || return 1
  for u in boot_volume.service alsa-restore.service; do
    mkdir -p "$ROOT/etc/systemd/system/$u.d" || return 1
    printf '[Unit]\nConditionPathExists=!/run/.a36-host-levels\n' \
      > "$ROOT/etc/systemd/system/$u.d/20-host-levels.conf" || return 1
  done
  for u in /etc/systemd/system/351mp.service /usr/lib/systemd/system/351mp.service /lib/systemd/system/351mp.service; do
    source=$(root_path "$ROOT" "$u") || return 1
    [ -f "$source" ] || continue
    { printf '[Service]\nExecStart=\n'
      awk '/^ExecStart=/ {
        sub(/^ExecStart=\/usr\/local\/bin\/fixvolume[.]sh([[:space:]]|$)/,
            "ExecStart=/usr/local/libexec/a36-session-fixvolume ")
        sub(/^ExecStart=\/usr\/local\/bin\/checkbrightonboot([[:space:]]|$)/,
            "ExecStart=/usr/local/libexec/a36-session-checkbright ")
        print
      }' "$source"
    } > "$ROOT/etc/systemd/system/351mp.service.d/20-audio-policy.conf" || return 1
    break
  done
}

# B1: boot dArkOSen's own init (systemd) as PID1 in a new PID namespace, so the session
# comes up the way dArkOS expects - ogage (controller), audio, governors, gamma, the
# EmulationStation service as the ark user - instead of us hand-starting pieces. Needs
# CONFIG_PID_NS in the kernel (added alongside CONFIG_BTRFS_FS). toybox unshare has no
# --mount-proc, so we mount a fresh /proc for the new pidns by hand before chroot. We
# boot systemd.unit=andr36oid-session.target (see install_session_units) rather than the
# default (multi-user) target, which would drag in the full, container-incompatible boot.
# The container stays up until the user picks "Shutdown" in dArkOS (systemd exits ->
# this call returns -> the EXIT trap restores Android); "Restart" re-execs and stays.
boot_subsystem_session() {
  has_init "$ROOT" || { log "rootfs has no init"; return 1; }
  set -- "$INIT"
  if root_file "$ROOT" /usr/lib/systemd/systemd || root_file "$ROOT" /lib/systemd/systemd; then
    if [ -d "$ROOT/usr/bin/emulationstation" ]; then
      install_session_units || return 1
      set -- "$@" systemd.unit=andr36oid-session.target
    fi
    set -- "$@" systemd.log_target=console systemd.log_level=info systemd.show_status=true
    mkdir -p "$ROOT/run/systemd/system.conf.d" "$ROOT/run/systemd/journald.conf.d"
    {
      printf '[Manager]\nDefaultEnvironment=ALSA_TMPDIR=/run/alsa TMPDIR=/tmp'
      if [ "$HANDOFF" = 1 ] && ! subsystem_muted; then
        printf ' PATH=/run/andr36oid-audio-bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'
      fi
      [ "$HANDOFF" = 0 ] && printf ' SDL_VIDEODRIVER=dummy SDL_KMSDRM_REQUIRE_DRM_MASTER=0'
      printf '\nDefaultStandardOutput=journal+console\nDefaultStandardError=journal+console\n'
    } > "$ROOT/run/systemd/system.conf.d/andr36oid.conf"
    printf '[Journal]\nForwardToConsole=yes\nTTYPath=/dev/console\n' > "$ROOT/run/systemd/journald.conf.d/andr36oid.conf"
  fi
  # The rootfs runs in a container: it has no block devices to mount, so an empty
  # fstab keeps init's "mount -a" from erroring on a missing/stale fstab.
  : > "$ROOT/etc/fstab" 2>/dev/null || true
  # MustardOS (R36S port) boots its own BusyBox init; adapt it to this kernel.
  if command -v mustardos_prepare >/dev/null; then
    mustardos_prepare || { log "MustardOS: cannot prepare the session"; return 1; }
  fi
  cpu_transition_end "guest init owns governor" || return 1
  log "boot rootfs init $INIT (PID namespace; console -> $STATE/boot.log)"
  SESSION_MODE=systemd
  run_in_subsystem "$@"
}

# Keep the codec silent for muted handoff sessions. The guest hotkey daemon
# retains brightness/gamma functions but receives a no-op amixer in its PATH.
# Verify the required route and every present volume alias on admission and
# throughout the session; a failing codec must not admit an audible payload.
MUTE_PIDFILE="$STATE/mute-guard.pid"
subsystem_muted() {
  # One immutable admission decision drives the marker, filter and watchdog.
  [ "${SESSION_MUTED:-$(getprop persist.andr36oid.subsystem.mute 2>/dev/null)}" = 1 ]
}
mute_all_once() {
  local control value failed=0
  for control in "Playback Path" "Master Playback Volume" "Playback Volume"; do
    if [ "$control" != "Playback Path" ]; then
      grep -Eq "^[0-9]+[[:space:]]+[A-Z]+[[:space:]]+[0-9]+[[:space:]]+${control}[[:space:]]" \
        "$STATE/mute-guard.controls" || continue
    fi
    if ! tinymix -D 0 "$control" 0 > /dev/null 2> "$STATE/mute-guard.error"; then
      log "NIGHT MUTE: write failed for $control: $(cat "$STATE/mute-guard.error")"
      failed=1
      continue
    fi
    if ! tinymix -D 0 -v "$control" > "$STATE/mute-guard.value" 2> "$STATE/mute-guard.error"; then
      log "NIGHT MUTE: readback failed for $control: $(cat "$STATE/mute-guard.error")"
      failed=1
      continue
    fi
    value=$(cat "$STATE/mute-guard.value")
    if [ "$control" = "Playback Path" ]; then
      [ "$value" = OFF ] && continue
      # "Keep the speaker amplifier on": the kernel keeps the path, and it is silent with the volumes at 0.
      case "$(cat /sys/module/snd_soc_rk817/parameters/spk_keep_on 2>/dev/null)" in Y|1) continue ;; esac
    elif printf '%s\n' "$value" | grep -Eq '^[[:space:]]*0([[:space:]]+0)*[[:space:]]*$'; then
      continue
    fi
    log "NIGHT MUTE: unsafe readback for $control: $value"
    failed=1
  done
  return "$failed"
}
# Boot ID plus /proc start time protects recovery from stale/recycled PIDs.
# Shell builtins only: the session watchers call these ten times a second, and
# every cat/awk they used to spawn cost a fork+exec on a memory-starved console.
process_start_time() {
  local stat
  { IFS= read -r stat < "/proc/$1/stat"; } 2>/dev/null || return 1
  # Fields after "(comm) " start at field 3, so starttime (22) is the 20th.
  set -- ${stat##*) }
  [ -n "${20:-}" ] || return 1
  echo "${20}"
}
recorded_process_alive() {
  local boot stat
  { boot=$(cat /proc/sys/kernel/random/boot_id); } 2>/dev/null || return 1
  [ "$3" = "$boot" ] || return 1
  case "$1:$2" in *[!0-9:]*|:*|*:) return 1 ;; esac
  [ "$(process_start_time "$1")" = "$2" ] && kill -0 "$1" 2>/dev/null || return 1
  { IFS= read -r stat < "/proc/$1/stat"; } 2>/dev/null || return 1
  case "$stat" in *') Z '*|*') X '*|'') return 1 ;; esac
}
mute_guard_owned() {
  [ "$(cat "$STATE/mute-guard.owner" 2>/dev/null)" = "$owner" ] &&
    [ "$(cat "$STATE/session.lock/pid" 2>/dev/null)" = "$owner_pid" ] &&
    recorded_process_alive "$owner_pid" "$owner_start" "$owner_boot" || return 1
  case "$(cat "/proc/$owner_pid/stat" 2>/dev/null)" in *') Z '*|*') X '*|'') return 1 ;; esac
}
# A mixer stalled during TERM must not complete a late mute after restoration.
# Freeze each parent before walking its children, so it cannot spawn another
# mixer/frontend between the sweep and its own termination.
# One shared deadline covers the entire tree, including blocked descendants.
process_deadline_reached() {
  local uptime rest
  read -r uptime rest < /proc/uptime
  [ "${uptime%%.*}" -ge "$MUTE_KILL_DEADLINE" ]
}
freeze_process() {
  local pid="$1" stamp="$2"
  [ "$(process_start_time "$pid")" = "$stamp" ] || return 1
  kill -STOP "$pid" 2>/dev/null || return 1
  while [ "$(process_start_time "$pid")" = "$stamp" ]; do
    case "$(cat "/proc/$pid/stat" 2>/dev/null)" in
      *') T '*|*') t '*) return 0 ;;
      *') Z '*|*') X '*|'') return 1 ;;
    esac
    process_deadline_reached && return 1
    sleep 0.1
  done
  return 1
}
kill_process_children() {
  local parent="$1" p stat child stamp failed=0 children="" task kids have_children=0
  # The runner also owns threaded processes. Linux lists a fork under the
  # calling TID, not necessarily under the group leader. Walk every thread in
  # the stopped process before killing it, or those children can be orphaned.
  for task in /proc/"$parent"/task/[0-9]*/children; do
    [ -r "$task" ] || continue
    have_children=1
    kids=
    { IFS= read -r kids < "$task"; } 2>/dev/null || :
    children="$children $kids"
  done
  if [ "$have_children" = 0 ]; then
    for p in /proc/[0-9]*; do
      process_deadline_reached && return 1
      { IFS= read -r stat < "$p/stat"; } 2>/dev/null || continue
      set -- ${stat##*) }
      [ "${2:-}" != "$parent" ] || children="$children ${p#/proc/}"
    done
  fi
  for child in $children; do
    stamp=$(process_start_time "$child") || continue
    if ! freeze_process "$child" "$stamp"; then
      case "$(cat "/proc/$child/stat" 2>/dev/null)" in *') Z '*|*') X '*|'') continue ;; esac
      [ "$(process_start_time "$child")" != "$stamp" ] || failed=1
      continue
    fi
    if ! kill_process_children "$child"; then failed=1; continue; fi
    kill -9 "$child" 2>/dev/null || :
    while [ "$(process_start_time "$child")" = "$stamp" ]; do
      case "$(cat "/proc/$child/stat" 2>/dev/null)" in *') Z '*|*') X '*|'') break ;; esac
      if process_deadline_reached; then failed=1; break; fi
      sleep 0.1
    done
  done
  return "$failed"
}
kill_tracked_tree() {
  local pid="$1" stamp="$2" boot="$3" uptime rest
  read -r uptime rest < /proc/uptime
  MUTE_KILL_DEADLINE=$(( ${uptime%%.*} + 4 ))
  recorded_process_alive "$pid" "$stamp" "$boot" || return 0
  if ! freeze_process "$pid" "$stamp"; then
    recorded_process_alive "$pid" "$stamp" "$boot" && return 1
    return 0
  fi
  # Keep a frozen parent alive if a child cannot be reaped. Its descendants
  # stay discoverable on retry instead of becoming unjournaled PID-1 orphans.
  kill_process_children "$pid" || return 1
  recorded_process_alive "$pid" "$stamp" "$boot" && kill -KILL "$pid" 2>/dev/null || :
  while recorded_process_alive "$pid" "$stamp" "$boot"; do
    process_deadline_reached && return 1
    sleep 0.1
  done
}
stop_mute_guard() {
  local pid stamp boot extra
  rm -f "$STATE/mute-guard.owner"
  if [ -r "$MUTE_PIDFILE" ] && read -r pid stamp boot extra < "$MUTE_PIDFILE" 2>/dev/null &&
     [ -z "$extra" ] && recorded_process_alive "$pid" "$stamp" "$boot"; then
    if ! kill_tracked_tree "$pid" "$stamp" "$boot"; then
      log "mute worker did not stop; retaining identity and codec snapshots; reboot may be required"
      return 1
    fi
    wait "$pid" 2>/dev/null || :
  fi
  rm -f "$MUTE_PIDFILE" "$MUTE_PIDFILE.tmp" "$STATE/mute-guard.ready" \
    "$STATE/mute-guard.failed" "$STATE/mute-guard.controls" "$STATE/mute-guard.value" "$STATE/mute-guard.error"
}

start_mute_guard() {
  { [ "$HANDOFF" = 1 ] && subsystem_muted; } || return 0
  command -v tinymix >/dev/null 2>&1 || { log "NIGHT MUTE requested but tinymix is missing; refusing session"; return 1; }
  local owner_pid owner_start owner_boot owner pid stamp identity tries=0
  owner_pid=$(cat "$STATE/session.lock/pid") || return 1
  owner_start=$(process_start_time "$owner_pid") || return 1
  owner_boot=$(cat /proc/sys/kernel/random/boot_id) || return 1
  owner="$owner_pid $owner_start $owner_boot"
  stop_mute_guard || return 1
  printf '%s\n' "$owner" > "$STATE/mute-guard.owner" || return 1
  (
    # Do not hold the session FIFO (or the saved console descriptors) open.
    exec </dev/null >/dev/null 2>&1 3>&- 4>&-
    trap 'exit 0' HUP INT TERM
    # $$ is the broker's PID in a subshell. Read the worker's actual PID using
    # the shell builtin, and wait for its durable identity before ANY mixer op.
    read -r pid identity < /proc/self/stat
    identity="$pid $(process_start_time "$pid") $owner_boot"
    while mute_guard_owned; do
      [ "$(cat "$MUTE_PIDFILE" 2>/dev/null)" != "$identity" ] || break
      tries=$((tries+1)); [ "$tries" -lt 100 ] || exit 1
      sleep 0.1
    done
    mute_guard_owned || exit 1
    if ! tinymix -D 0 > "$STATE/mute-guard.controls" 2> "$STATE/mute-guard.error"; then
      log "NIGHT MUTE: cannot enumerate mixer controls: $(cat "$STATE/mute-guard.error")"
      : > "$STATE/mute-guard.failed"; exit 1
    fi
    if ! mute_all_once; then : > "$STATE/mute-guard.failed"; exit 1; fi
    # Optional hardware-master setup also touches the shared codec. Keep it in
    # this recorded worker, with the route already OFF, then verify mute again
    # because the setup sets a default master volume.
    enable_hardware_master
    if ! mute_all_once; then : > "$STATE/mute-guard.failed"; exit 1; fi
    mute_guard_owned || exit 1
    printf '%s\n' "$identity" > "$STATE/mute-guard.ready" || exit 1
    tries=0
    while mute_guard_owned; do
      sleep 1
      mute_guard_owned || break
      if mute_all_once; then tries=0; else tries=$((tries+1)); fi
      if [ "$tries" -ge 3 ]; then
        log "NIGHT MUTE: enforcement failed three times; ending session"
        : > "$STATE/mute-guard.failed"
        : > "$ROOT/run/.a36-session-failed"
        : > "$ROOT/run/.a36-session-exit"
        kill_subsystem_payload
        exit 1
      fi
    done
  ) &
  pid=$!
  if ! stamp=$(process_start_time "$pid") ||
     ! printf '%s %s %s\n' "$pid" "$stamp" "$owner_boot" > "$MUTE_PIDFILE.tmp" ||
     ! mv -f "$MUTE_PIDFILE.tmp" "$MUTE_PIDFILE"; then
    # No mixer operation can start before publication. Bound this failure too.
    [ -z "${stamp:-}" ] || kill_tracked_tree "$pid" "$stamp" "$owner_boot" || :
    stop_mute_guard; return 1
  fi
  identity="$pid $stamp $owner_boot"
  while mute_guard_owned && recorded_process_alive "$pid" "$stamp" "$owner_boot"; do
    [ ! -f "$STATE/mute-guard.failed" ] || break
    if [ "$(cat "$STATE/mute-guard.ready" 2>/dev/null)" = "$identity" ]; then
      log "NIGHT MUTE on: verified codec silence; watchdog owns all mixer operations"
      return 0
    fi
    tries=$((tries+1)); [ "$tries" -lt 100 ] || break
    sleep 0.1
  done
  log "NIGHT MUTE: initial silence could not be verified; refusing session"
  stop_mute_guard
  return 1
}

# Prepare policy after /run is mounted, before any session daemon or frontend.
# The same boundary covers wrapper, bare, standalone ports and real init.
prepare_session_policy() {
  prepare_storage_tools || return 1
  rm -f "$ROOT/run/.a36-handoff" "$ROOT/run/.a36-muted" \
    "$ROOT/run/.a36-session-exit" "$ROOT/run/.a36-session-failed" "$ROOT/run/.a36-session-poweroff" "$ROOT/run/.a36-session-reboot" "$ROOT/run/.a36-session-sleep" "$ROOT/run/.a36-sleeping" \
    "$ROOT/run/.a36-es-stopped" "$ROOT/run/.a36-es-start" "$ROOT/run/.a36-es-restart" "$ROOT/run/.a36-es-config"
  rm -f "$ROOT/run/.a36-host-audio" "$ROOT/run/.a36-davos" "$ROOT/run/.a36-usb-dac" "$ROOT/run/.a36-frontend.sid"
  if [ "$HANDOFF" = 1 ] && ! subsystem_muted; then
    : > "$ROOT/run/.a36-host-audio" || return 1
    mkdir -p "$ROOT/run/andr36oid-audio-bin" || return 1
    # Ogage still owns volume/brightness. Suppress only its route commands,
    # including its quoted sset spelling; forward volume operations unchanged.
    cat > "$ROOT/run/andr36oid-audio-bin/amixer" <<'AUDIO_ROUTE' || return 1
#!/bin/sh
if [ -f /run/.a36-host-audio ]; then
  for arg do
    case "$arg" in *'Playback Path'*) exit 0 ;; esac
  done
fi
exec /usr/bin/amixer "$@"
AUDIO_ROUTE
    chmod 0755 "$ROOT/run/andr36oid-audio-bin/amixer" || return 1
  fi
  [ "$HANDOFF" != 1 ] || : > "$ROOT/run/.a36-handoff"
  if subsystem_muted; then : > "$ROOT/run/.a36-muted"; fi
  if session_uses_init; then
    echo systemd > "$ROOT/run/.a36-session-manager"
  else
    echo wrapper > "$ROOT/run/.a36-session-manager"
  fi
  install_systemctl_shim || return 1
  A36_FRONTEND_LOOP=0
  if [ "$HANDOFF" = 1 ] && ! session_uses_init && davos_rootfs; then
    prepare_davos_session || return 1
  elif [ "$(field "${CONTAINER_DESCRIPTOR:-}" system)" = darkosen ] ||
       [ "$(container_system "${RECORD:-}" "$(basename -- "${SOURCE:-${IMAGE:-none}}")")" = darkosen ]; then
    prepare_darkosen_emulator_aliases
  fi
}

# Repair native blanking without enabling host suspend or touching DRM/DPMS.
capture_live_backlight() {
  local source node value current snapshot='' old temporary
  source="$STATE/session.live-brightness"
  [ -r "$source" ] || source="$STATE/session.brightness"
  [ -r "$source" ] || return 1
  while read -r node value; do
    case "$node" in /sys/devices/*/brightness) ;; *) return 1 ;; esac
    current=$(cat "$node" 2>/dev/null) || return 1
    case "$current" in ''|*[!0-9]*) return 1 ;; esac
    [ "$current" -le 0 ] || value=$current
    case "$value" in ''|*[!0-9]*) return 1 ;; esac
    [ "$value" -gt 0 ] || return 1
    snapshot="${snapshot}${snapshot:+
}$node $value"
  done < "$source"
  old=$(cat "$STATE/session.live-brightness" 2>/dev/null) || old=
  if [ -r "$STATE/session.live-brightness" ] && [ "$snapshot" = "$old" ]; then return 0; fi
  temporary=$(mktemp "$STATE/.live-brightness.XXXXXX") || return 1
  if { [ -z "$snapshot" ] || printf '%s\n' "$snapshot"; } > "$temporary" && chmod 0600 "$temporary" &&
     mv -f "$temporary" "$STATE/session.live-brightness"; then return 0; fi
  rm -f "$temporary"
  return 1
}
prepare_live_backlight() {
  local n=0
  rm -f "$STATE/session.live-brightness" || return 1
  capture_live_backlight && return 0
  if [ "${A36_DIRECT_BOOT:-0}" = 1 ]; then
    local node value maximum
    while read -r node value; do
      maximum=$(cat "${node%/brightness}/max_brightness" 2>/dev/null) || return 1
      case "$maximum" in ''|*[!0-9]*) return 1 ;; esac
      [ "$maximum" -gt 0 ] || return 1
      value=$((maximum/3)); [ "$value" -gt 0 ] || value=1
      printf '%s\n' "$value" > "$node" || return 1
    done < "$STATE/session.brightness"
    capture_live_backlight
    return $?
  fi
  # A launch from a sleeping Android screen must establish a visible guest
  # level before framework handoff. Keep the Android restore snapshot intact.
  timeout -k 1 2 /system/bin/input keyevent 224 </dev/null >/dev/null 2>&1 || :
  while [ "$n" -lt 20 ]; do
    capture_live_backlight && return 0
    sleep 0.1; n=$((n+1))
  done
  log "backlight: could not turn on the screen before handoff"
  return 1
}
live_backlight_allowed() {
  [ "${A36_BACKLIGHT_GUARD:-1}" = 1 ] &&
    [ "$HANDOFF" = 1 ] && [ "$DID_HANDOFF" = 1 ] &&
    [ -f "$ROOT/run/.a36-handoff" ] &&
    [ ! -f "$ROOT/run/.a36-session-exit" ] && [ ! -f "$ROOT/run/.a36-session-reboot" ]
}
davmp3_screen_off() {
  local note found= p comm stamp
  [ -f "$ROOT/run/.a36-davos" ] || return 1
  for note in "$ROOT"/tmp/davmp3-brightness-*; do
    [ -f "$note" ] && [ ! -L "$note" ] && { found=1; break; }
  done
  [ -n "$found" ] || return 1
  # The note outlives the player; only a running DavMP3 can hold the panel dark.
  # Called every second: recheck the player found last time, and scan /proc
  # once per set of notes (a note left by a player that has gone is skipped after that).
  p=${DAVMP3_PID:-}
  if [ -n "$p" ] && { IFS= read -r comm < "/proc/$p/comm"; } 2>/dev/null &&
     case "$comm" in davmp3|davmp3d) true ;; *) false ;; esac && [ "/proc/$p/root" -ef "$ROOT" ]; then
    return 0
  fi
  DAVMP3_PID=
  stamp=$(stat -c '%n:%i:%Y' "$ROOT"/tmp/davmp3-brightness-* 2>/dev/null)
  [ "$stamp" != "${DAVMP3_STALE_NOTE:-}" ] || return 1
  for p in /proc/[0-9]*; do
    { IFS= read -r comm < "$p/comm"; } 2>/dev/null || continue
    case "$comm" in davmp3|davmp3d) [ "$p/root" -ef "$ROOT" ] && { DAVMP3_PID=${p#/proc/}; return 0; } ;; esac
  done
  DAVMP3_STALE_NOTE=$stamp
  return 1
}
restore_live_backlight() {
  live_backlight_allowed || return 0
  # While the sleep handler holds the panel dark for a real suspend, leave it be.
  [ ! -f "$ROOT/run/.a36-sleeping" ] || return 0
  # DavMP3's screen-off (Power) keeps the music playing; it notes the level
  # to restore in /tmp until the screen is back on.
  davmp3_screen_off && return 0
  capture_live_backlight || return 1
  local node value current
  while read -r node value; do
    case "$node" in /sys/devices/*/brightness) ;; *) continue ;; esac
    case "$value" in ''|*[!0-9]*) continue ;; esac
    [ "$value" -gt 0 ] || continue
    current=$(cat "$node" 2>/dev/null) || continue
    [ "$current" = 0 ] || continue
    live_backlight_allowed || return 0
    # Repair only zero, using the latest positive guest value. The separate
    # Android restore snapshot can legitimately contain zero from screen-off.
    if printf '%s\n' "$value" > "$node"; then
      log "backlight guardian: restored $node from 0 to $value"
    else
      log "backlight guardian: could not restore $node"
    fi
  done < "$STATE/session.live-brightness"
}
# Keep the last positive guest level before blanking, then restore that level
# after sleep. Never use the Android screen-off snapshot for a visible wake.
blank_session_backlight() {
  local want=$1 node value current failed=0
  if [ "$want" = 0 ]; then capture_live_backlight || return 1; fi
  [ -r "$STATE/session.live-brightness" ] || return 1
  while read -r node value; do
    case "$node" in /sys/devices/*/brightness) ;; *) continue ;; esac
    if [ "$want" = 0 ]; then
      printf '0\n' > "$node" 2>/dev/null || :
    else
      case "$value" in ''|*[!0-9]*) failed=1; continue ;; esac
      [ "$value" -gt 0 ] || { failed=1; continue; }
      if printf '%s\n' "$value" > "$node" 2>/dev/null &&
         current=$(cat "$node" 2>/dev/null) && [ "$current" = "$value" ]; then
        log "sleep: restored screen brightness to $value"
      else failed=1; fi
    fi
  done < "$STATE/session.live-brightness"
  [ "$failed" = 0 ]
}
capture_session_wake_sources() {
  local phase=$1
  # Read-only snapshots for IRQ deltas and active sources; never read the
  # potentially blocking /sys/power/wakeup_count here.
  cat /proc/interrupts 2>/dev/null > "$STATE/sleep.interrupts.$phase" || :
  if ! cat /sys/kernel/debug/wakeup_sources 2>/dev/null > "$STATE/sleep.wakeup_sources.$phase"; then
    cat /d/wakeup_sources 2>/dev/null > "$STATE/sleep.wakeup_sources.$phase" || :
  fi
}

session_wifi_owns_link() {
  [ "$DID_HANDOFF" = 1 ] && [ -f "$STATE/session.handoff" ] &&
    [ ! -e "$ROOT/run/.a36-session-exit" ] && [ ! -e "$ROOT/run/.a36-session-reboot" ] &&
    [ "$(getprop init.svc.wpa_supplicant)" = running ] || return 1
  [ "${A36_DIRECT_BOOT:-0}" != 1 ] || return 0
  [ "$(getprop init.svc.zygote)" = stopped ] || return 1
  case "$(getprop init.svc.zygote_secondary)" in ''|stopped) return 0 ;; esac
  return 1
}

session_wifi_status() {
  local status key value wifi_state=
  [ "$(cat /sys/class/net/wlan0/carrier 2>/dev/null)" = 1 ] || return 1
  status=$("${GUEST:-/system/bin/andr36oid-guest}" --session-wifi status 2>/dev/null) || return 1
  wifi_seen_id=; wifi_seen_bssid=
  while IFS='=' read -r key value; do
    case "$key" in
      wpa_state) wifi_state=$value ;;
      id) wifi_seen_id=$value ;;
      bssid) wifi_seen_bssid=$value ;;
    esac
  done <<STATUS
$status
STATUS
  [ "$wifi_state" = COMPLETED ] || return 1
  case "$wifi_seen_id" in ''|*[!0-9]*) return 1 ;; esac
  case "$wifi_seen_bssid" in
    [0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]) return 0 ;;
  esac
  return 1
}

session_wifi_addresses() {
  ip -o -4 addr show dev wlan0 scope global 2>/dev/null |
    awk '$3 == "inet" {print $4}'
}

session_wifi_routes() {
  ip -o -4 route show table all dev wlan0 2>/dev/null |
    awk '$1 == "default" || $1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/ {
      gsub(/ +linkdown( |$)/, " "); sub(/ +$/, ""); print
    }'
}

session_wifi_recovery_event() {
  dmesg 2>/dev/null | awk '/RK915: .*fw error recovery end/ {last=$0} END {if (last) print last}'
}

session_wifi_gateway_alive() {
  ping -I wlan0 -c 1 -W 1 "$wifi_gateway" >/dev/null 2>&1
}

snapshot_session_wifi() {
  session_wifi_owns_link || return 0
  if ! session_wifi_status; then
    [ "$(cat /sys/class/net/wlan0/carrier 2>/dev/null)" != 1 ] ||
      log "sleep: Wi-Fi control unavailable before suspend"
    return 0
  fi
  wifi_id=$wifi_seen_id
  wifi_bssid=$wifi_seen_bssid
  wifi_addresses=$(session_wifi_addresses)
  wifi_routes=$(session_wifi_routes)
  wifi_gateway=$(printf '%s\n' "$wifi_routes" | awk '$1=="default" && $2=="via" {print $3; exit}')
  if [ -n "$wifi_gateway" ] && session_wifi_gateway_alive; then wifi_probe=1; fi
  wifi_recovery=$(session_wifi_recovery_event)
}

restore_session_wifi_ipv4() {
  local address current routes route
  current=$(session_wifi_addresses)
  for address in $current; do
    # A newly configured address wins over our saved lease.
    if ! printf '%s\n' "$wifi_addresses" | grep -Fqx "$address"; then
      log "sleep: Wi-Fi has a new IPv4 address; skipped saved state"
      return 0
    fi
  done
  for address in $wifi_addresses; do
    session_wifi_owns_link || return 1
    printf '%s\n' "$current" | grep -Fqx "$address" ||
      ip -4 addr add "$address" dev wlan0 2>/dev/null || return 1
  done
  routes=$(session_wifi_routes)
  # Connected routes must precede a default via their gateway. Keep each
  # original table and metric. `add` cannot replace an existing route.
  while IFS= read -r route; do
    [ -n "$route" ] || continue
    printf '%s\n' "$routes" | grep -Fqx "$route" && continue
    session_wifi_owns_link || return 1
    # Tokens are from iproute2 for the fixed wlan0 device.
    if ! ip -4 route add $route 2>/dev/null &&
       ! session_wifi_routes | grep -Fqx "$route"; then
      return 1
    fi
  done <<ROUTES
$(printf '%s\n' "$wifi_routes" | awk '$1=="default" {defaults=defaults $0 "\n"; next} {print} END {printf "%s", defaults}')
ROUTES
}

session_wifi_recovered() {
  session_wifi_status || return 1
  if [ "$wifi_seen_id" != "$wifi_id" ] || [ "$wifi_seen_bssid" != "$wifi_bssid" ]; then
    log "sleep: Wi-Fi associated to a different link; skipped saved IPv4 state"
    return 0
  fi
  restore_session_wifi_ipv4 || return 1
  [ "$wifi_probe" = 0 ] || session_wifi_gateway_alive
}

wait_session_wifi() {
  local uptime rest deadline
  read -r uptime rest < /proc/uptime
  deadline=$(( ${uptime%%.*} + $1 ))
  while :; do
    session_wifi_owns_link || return 1
    session_wifi_recovered && return 0
    read -r uptime rest < /proc/uptime
    [ "${uptime%%.*}" -lt "$deadline" ] || return 1
    sleep 0.5
  done
}

resume_session_wifi() {
  local recovery error
  [ -n "$wifi_id" ] && session_wifi_owns_link || return 0
  recovery=$(session_wifi_recovery_event)
  if { [ -z "$recovery" ] || [ "$recovery" = "$wifi_recovery" ] || [ "$wifi_probe" = 1 ]; } &&
     session_wifi_recovered; then
    log "sleep: Wi-Fi link ready after resume"
    return 0
  fi
  log "sleep: Wi-Fi link lost or firmware reloaded; requesting reassociation"
  session_wifi_owns_link || return 0
  if error=$("${GUEST:-/system/bin/andr36oid-guest}" --session-wifi reassociate 2>&1); then
    # Let the supplicant begin the scan before considering a reported link.
    sleep 1
    if wait_session_wifi 4; then
      log "sleep: Wi-Fi reassociated; kept session DNS"
      return 0
    fi
  else
    log "sleep: Wi-Fi reassociation request failed: ${error:-no control response}"
  fi
  session_wifi_owns_link || return 0
  log "sleep: Wi-Fi still unavailable; resetting wlan0 with supplicant kept"
  if timeout -k 1 2 ip link set wlan0 down; then sleep 0.2; fi
  # Pair the down request with up even if the driver timed out returning it.
  if ! timeout -k 1 2 ip link set wlan0 up; then
    log "sleep: Wi-Fi could not bring wlan0 up; Android will recover on exit"
    return 0
  fi
  session_wifi_owns_link || return 0
  "${GUEST:-/system/bin/andr36oid-guest}" --session-wifi reassociate >/dev/null 2>&1 || :
  if wait_session_wifi 6; then
    log "sleep: Wi-Fi recovered after interface reset; kept session DNS"
  else
    log "sleep: Wi-Fi recovery timed out; Android will recover on exit"
  fi
}

session_wake_reason() {
  local wake irq action
  wake=$(cat /sys/kernel/wakeup_reasons/last_resume_reason 2>/dev/null) || wake=
  case "$wake" in ''|unknown|Unknown) ;; *) printf '%s\n' "$wake"; return 0 ;; esac
  irq=$(cat /sys/power/pm_wakeup_irq 2>/dev/null) || irq=
  case "$irq" in ''|0|*[!0-9]*) printf 'unknown\n'; return 0 ;; esac
  action=$(cat "/sys/kernel/irq/$irq/actions" 2>/dev/null) || action=
  printf 'irq %s%s\n' "$irq" "${action:+ $action}"
}

log_session_wakeup_candidates() {
  local sources
  sources=$(awk '
    FNR == 1 {next}
    NR == FNR {before[$1]=$4; next}
    $4 ~ /^[0-9]+$/ && $4 > before[$1] {printf "%s%s", sep, $1; sep=", "}
  ' "$STATE/sleep.wakeup_sources.before" "$STATE/sleep.wakeup_sources.after")
  [ -z "$sources" ] || log "sleep: wakeup counter increased for $sources"
}

# A short power press (-> /run/.a36-session-sleep via the shim) is a real sleep,
# not an exit. The guest cannot reach /sys/power/state (read-only bind); the
# broker runs on Android as root and drives the same suspend-to-RAM the device
# already wakes from on its power key. Blank the panel first so there is no
# bright flash across the transition; the kernel freezer pauses the guest for us.
do_session_sleep() {
  cpu_transition_end sleep
  local sleep_worker saved_traps sleep_rc
  saved_traps=$(trap)
  # Isolate cleanup traps in a worker, with the watcher forwarding termination
  # and waiting for restoration before it exits.
  (
    rm -f "$ROOT/run/.a36-session-sleep"
    local error="$STATE/sleep.error" t0 t1 elapsed rc wake mem_ok=0
    local wifi_id= wifi_bssid= wifi_seen_id= wifi_seen_bssid= wifi_addresses= wifi_routes=
    local wifi_gateway= wifi_probe=0 wifi_recovery=
    local wake_mask_node=/sys/module/rockchip_pm_config/parameters/sleep_wakeup
    local wake_mask_saved= current digits masked actual rest supply powered=0
    : > "$ROOT/run/.a36-sleeping" || return 1
    trap '
      rc=$?
      if [ -n "$wake_mask_saved" ]; then
        if printf "%s\n" "$wake_mask_saved" > "$wake_mask_node" &&
           read -r actual rest < "$wake_mask_node" && [ "$actual" = "$wake_mask_saved" ]; then
          log "sleep: restored sleep_wakeup=$wake_mask_saved"
        else
          rc=1
          log "sleep: ERROR restoring sleep_wakeup=$wake_mask_saved"
        fi
      fi
      rm -f "$ROOT/run/.a36-sleeping"
      if ! blank_session_backlight 1; then
        rc=1
        log "sleep: could not restore the screen brightness"
      fi
      if [ "$rc" = 0 ] && [ "$mem_ok" = 1 ]; then resume_session_wifi; fi
      exit "$rc"
    ' EXIT
    trap 'exit 1' HUP INT TERM
    blank_session_backlight 0 || { log "sleep: could not save the screen brightness; refusing suspend"; exit 1; }
    for supply in /sys/class/power_supply/ac /sys/class/power_supply/usb; do
      if [ "$(cat "$supply/online" 2>/dev/null)" = 1 ] ||
         grep -q '^POWER_SUPPLY_ONLINE=1$' "$supply/uevent" 2>/dev/null; then
        powered=1
        break
      fi
    done
    if [ "$powered" = 1 ]; then
      # PX30 USB_WKUP_EN is bit 7, also exposed by DeepSleepFragment. Do not
      # disable GPIO/PMIC wake: the power key shares the PMIC's parent IRQ.
      # The getter includes "default ..."; only its first token is writable.
      if ! read -r current rest 2>/dev/null < "$wake_mask_node"; then
        log "sleep: cannot read USB wake policy while externally powered; refusing suspend"
        exit 1
      fi
      case "$current" in 0x*) digits=${current#0x} ;; *) digits= ;; esac
      case "$digits" in ''|*[!0-9a-fA-F]*)
        log "sleep: invalid sleep_wakeup=$current; refusing suspend"
        exit 1 ;;
      esac
      [ "${#digits}" -le 8 ] || { log "sleep: oversized sleep_wakeup; refusing suspend"; exit 1; }
      if [ "$((current & 128))" != 0 ]; then
        masked=$(printf '0x%x' "$((current & ~128))")
        # Save before attempting the write so a failed/partial change is undone.
        wake_mask_saved=$current
        if ! printf '%s\n' "$masked" 2>"$error" > "$wake_mask_node" ||
           ! read -r actual rest 2>>"$error" < "$wake_mask_node" ||
           [ "$actual" != "$masked" ]; then
          log "sleep: could not mask USB wake; refusing suspend: $(cat "$error" 2>/dev/null)"
          exit 1
        fi
        log "sleep: external power; masked USB wake sleep_wakeup=$current->$masked (power-key wake retained)"
      else
        log "sleep: external power; USB wake already disabled (sleep_wakeup=$current)"
      fi
    fi
    # A future RTC alarm wakes healthy suspend and cannot rescue the clone's
    # deep-sleep wake hang (which needs reset/power-off). Leave alarms untouched;
    # detect an immediate return without scheduling a wake or retrying suspend.
    # Let the requesting press/release settle. Do not read wakeup_count here:
    # its blocking read can wait indefinitely while a wake source stays active.
    snapshot_session_wifi
    sleep 1
    log "sleep: suspending SoC (no RTC safety alarm)"
    capture_session_wake_sources before
    # Wall time advances during suspend, unlike CLOCK_MONOTONIC on Linux.
    t0=$(date +%s)
    if printf 'mem\n' 2>"$error" > /sys/power/state; then
      t1=$(date +%s)
      elapsed=$((t1-t0))
      mem_ok=1
      wake=$(session_wake_reason)
      if [ "$elapsed" -lt 3 ]; then
        # A quick intentional wake is indistinguishable from an abort here.
        # Both recover the panel and guardian below; never auto-retry.
        log "sleep: mem returned after ${elapsed}s (instant abort or early wake); wake=$wake"
      else
        log "sleep: mem returned successfully after ${elapsed}s; wake=$wake"
      fi
    else
      rc=$?
      log "sleep: mem failed rc=$rc: $(cat "$error" 2>/dev/null)"
    fi
    capture_session_wake_sources after
    if [ "$mem_ok" = 1 ] && [ "$wake" = unknown ]; then log_session_wakeup_candidates; fi
  ) &
  sleep_worker=$!
  trap 'kill -TERM "$sleep_worker" 2>/dev/null || :; wait "$sleep_worker" 2>/dev/null || :; exit 1' HUP INT TERM
  if wait "$sleep_worker"; then sleep_rc=0; else sleep_rc=$?; fi
  trap - HUP INT TERM
  eval "$saved_traps"
  return "$sleep_rc"
}

# A marker must interrupt the foreground payload, including a standalone port or
# the wrapper's infinite RetroArch boot loop. Keep this watcher outside the chroot.
watch_session_markers() {
  local payload="$1" maintenance="${2:-0}" stamp boot backlight_ticks=0 sleep_cooldown=0 input_ticks=0 leave_watch=
  exec </dev/null >/dev/null 2>&1 3>&- 4>&-
  stamp=$(process_start_time "$payload") || return 0
  boot=$(cat /proc/sys/kernel/random/boot_id)
  while :; do
    if [ -f "$ROOT/run/.a36-session-exit" ] || [ -f "$ROOT/run/.a36-session-reboot" ]; then
      kill -KILL "$payload" 2>/dev/null
      kill_subsystem_payload
      return 0
    fi
    # Real sleep: suspend the SoC, hold the session. The debounce swallows the
    # wake press so the guest's power handler cannot immediately re-sleep.
    # The 30 ticks below are about 3 seconds at this loop's 0.1s interval.
    if [ "$sleep_cooldown" -gt 0 ]; then
      sleep_cooldown=$((sleep_cooldown-1))
      [ ! -f "$ROOT/run/.a36-session-sleep" ] || rm -f "$ROOT/run/.a36-session-sleep"
    elif [ -f "$ROOT/run/.a36-session-sleep" ]; then
      do_session_sleep
      sleep_cooldown=30
      continue
    fi
    if [ "$maintenance" = 1 ] &&
       { [ -f "$ROOT/run/.a36-es-stopped" ] || [ -f "$ROOT/run/.a36-es-start" ] ||
         [ -f "$ROOT/run/.a36-es-restart" ]; }; then
      # Stop the tracked wrapper and its actual frontend (including RA), while
      # leaving the session and unrelated maintenance/hotkey processes alive.
      kill_tracked_tree "$payload" "$stamp" "$boot"
      return 0
    fi
    # DavOS restarts ES inside its guest; it waits for this before it does.
    if [ -f "$ROOT/run/.a36-es-config" ]; then
      prepare_es_config || log 'ES systems file: not prepared for the ES restart'
      rm -f "$ROOT/run/.a36-es-config"
    fi
    recorded_process_alive "$payload" "$stamp" "$boot" || return 0
    # Reuse this payload-bound host watcher; no extra daemon to outlive cleanup.
    if [ "$backlight_ticks" = 0 ]; then
      restore_live_backlight
      follow_davos_usb_audio
      backlight_ticks=10
    fi
    backlight_ticks=$((backlight_ticks-1))
    # Systems whose own udev cannot run here (MustardOS) get nodes for input
    # devices that appear during the session.
    if [ "$input_ticks" = 0 ]; then
      if [ -f "$ROOT/run/.a36-input-follow" ]; then
        mustardos_input_tick
        [ -n "$leave_watch" ] || { mustardos_leave_watch "$payload" & leave_watch=$!; }
      fi
      input_ticks=3
    fi
    input_ticks=$((input_ticks-1))
    sleep 0.1
  done
}
run_session_payload() {
  local payload watcher rc
  "$@" & payload=$!
  watch_session_markers "$payload" "${FRONTEND_MAINTENANCE:-0}" & watcher=$!
  wait "$payload"; rc=$?
  if [ ! -f "$ROOT/run/.a36-session-exit" ] && [ ! -f "$ROOT/run/.a36-session-reboot" ] &&
     { [ "${FRONTEND_MAINTENANCE:-0}" != 1 ] ||
       { [ ! -f "$ROOT/run/.a36-es-stopped" ] && [ ! -f "$ROOT/run/.a36-es-start" ] &&
         [ ! -f "$ROOT/run/.a36-es-restart" ]; }; }; then
    kill "$watcher" 2>/dev/null || :
  fi
  wait "$watcher" 2>/dev/null || :
  return "$rc"
}


direct_leave_choice() {
  local descriptor name rotation locale brightness choice
  DIRECT_EXIT_POWER=
  # Cancel the automatic watcher before retiring the guest's display/input
  # processes. The final destination is published only after the choice.
  if ! boot_user_exit choosing; then
    log 'leave choice: cancellation unavailable; returning to Android'
    boot_exit_destination android
    return 0
  fi
  descriptor=$(container_descriptor "${FAMILY:-}") || descriptor=
  name=$(boot_container_label "$descriptor")
  rotation=$(getprop ro.surface_flinger.primary_display_orientation)
  case "$rotation" in
    ORIENTATION_90) rotation=90;; ORIENTATION_180) rotation=180;; ORIENTATION_270) rotation=270;;
    ORIENTATION_0) rotation=0;; *) rotation=$(getprop ro.sf.hwrotation);;
  esac
  case "$rotation" in 0|90|180|270) :;; *) rotation=0;; esac
  locale=$(getprop persist.sys.locale)
  brightness="$STATE/session.live-brightness"
  [ -s "$brightness" ] || brightness="$STATE/session.brightness"
  choice=android
  if timeout -k 1 3 "$GUEST" --stop-guest-root "$ROOT" >> "$LOG" 2>&1; then
    if ! choice=$(timeout -k 1 33 "$GUEST" --leave-menu "$name" "$rotation" "$locale" "$brightness" 2>> "$LOG"); then
      choice=android
      log 'leave choice: display/input unavailable or timed out; returning to Android'
      attempt_call note screen_unavailable
    fi
  else
    log 'leave choice: guest display did not retire; returning to Android'
  fi
  # Only the native helper's exact successful explicit choice can power off.
  case "$choice" in
    shutdown)
      if printf 'shutdown\n' > "$STATE/direct.power"; then
        DIRECT_EXIT_POWER=shutdown
        boot_exit_destination power_off
        log 'leave choice: Power off confirmed'
        return 0
      fi ;;
  esac
  rm -f "$STATE/direct.power"
  DIRECT_EXIT_POWER=
  boot_exit_destination android
  log 'leave choice: Android selected or safe default'
}

run_es_wrapper() {
  find_es "$ROOT" || { log "rootfs has no EmulationStation target"; return 1; }
  start_hotkeys
  # dArkOS leans on systemd to keep ES alive across a crash or a settings-driven
  # restart; we have none, so re-launch ES ourselves when its wrapper exits. Only an
  # explicit power-off/suspend (-> /run/.a36-session-exit via the systemctl shim), a
  # clean quit, or a crash-loop ends the session; a reboot/restart re-launches. Bound
  # the rate so a pathological crash cannot trap the user inside the subsystem.
  local rc tries=0 window now retry_limit
  retry_limit=$(getprop persist.andr36oid.subsystem.retries)
  case "$retry_limit" in 1|2|3|4|5) : ;; *) retry_limit=3;; esac
  window=$(date +%s 2>/dev/null) || window=0
  while :; do
    log "launch EmulationStation via $ES (log -> $SESSION_OUT)"
    if [ "${A36_FRONTEND_LOOP:-0}" = 1 ]; then
      # The guest restarts its own frontend after a stop/start (DavOS).
      FRONTEND_MAINTENANCE=0 XDG_RUNTIME_DIR=/run/user/0 run_session_payload run_in_subsystem /bin/sh -lc 'exec "$1"' subsystem-es "$ES"
    elif root_file "$ROOT" /bin/sh; then
      FRONTEND_MAINTENANCE=1 XDG_RUNTIME_DIR=/run/user/0 run_session_payload run_in_subsystem /bin/sh -lc 'exec "$1"' subsystem-es "$ES"
    else
      FRONTEND_MAINTENANCE=1 XDG_RUNTIME_DIR=/run/user/0 run_session_payload run_in_subsystem "$ES"
    fi
    rc=$?
    # The frontend loop has ended with its guest: nothing there can start it.
    [ "${A36_FRONTEND_LOOP:-0}" != 1 ] || rm -f "$ROOT/run/.a36-es-stopped"
    # A stop request precedes finish.sh's unbounded sync, or maintenance. Wait
    # for its explicit next action instead of guessing how long it might take.
    while [ -f "$ROOT/run/.a36-es-stopped" ]; do
      { [ -f "$ROOT/run/.a36-session-exit" ] || [ -f "$ROOT/run/.a36-session-reboot" ]; } && break
      session_active || break
      sleep 0.1
    done
    if [ -f "$ROOT/run/.a36-session-exit" ]; then
      if [ -f "$ROOT/run/.a36-session-failed" ]; then
        attempt_call step 6 end failed
        attempt_call fail audio_input_failed
        log 'audio safety guard ended the session; returning to Android'
        return 1
      fi
      if [ "${A36_DIRECT_BOOT:-0}" = 1 ] && [ -s "$ROOT/run/.a36-session-poweroff" ]; then
        log "guest power request: $(cat "$ROOT/run/.a36-session-poweroff")"
        direct_leave_choice
        break
      fi
      boot_user_exit || :
      rm -f "$ROOT/run/.a36-session-exit"; log "power off from subsystem; returning to Android"; break
    fi
    if [ -f "$ROOT/run/.a36-session-reboot" ]; then
      if [ "${A36_DIRECT_BOOT:-0}" = 1 ]; then
        boot_user_exit reboot || :
        if printf 'reboot\n' > "$STATE/direct.power"; then
          DIRECT_EXIT_POWER=reboot
          log 'reboot from direct container; clean init reboot requested'
        else
          DIRECT_EXIT_POWER=
          boot_exit_destination android
          log 'reboot choice could not be recorded; returning to Android'
        fi
        break
      fi
      kill_subsystem_payload
      rm -f "$ROOT/run/.a36-session-reboot" "$ROOT/run/.a36-es-stopped" "$ROOT/run/.a36-es-start" "$ROOT/run/.a36-es-restart" "$ROOT/run/.a36-frontend.sid"
      log "restart from subsystem; relaunching EmulationStation"
      start_hotkeys
      continue
    fi
    session_active || break
    if [ -f "$ROOT/run/.a36-es-start" ] || [ -f "$ROOT/run/.a36-es-restart" ]; then
      rm -f "$ROOT/run/.a36-es-start" "$ROOT/run/.a36-es-restart"; continue
    fi
    [ "${rc:-1}" = 0 ] && { boot_user_exit || :; log "EmulationStation exited cleanly; returning to Android"; break; }
    now=$(date +%s 2>/dev/null) || now=0
    [ $((now - window)) -gt 60 ] && { tries=0; window=$now; }
    tries=$((tries+1))
    [ "$tries" -ge "$retry_limit" ] && { log "EmulationStation exited repeatedly; returning to Android"; break; }
    log "EmulationStation exited unexpectedly (rc=$rc); relaunching (attempt $tries)"
  done
}


# Boot receivers also run after a scan or session, so Settings need not wait
# for another reboot. A stopped Android framework will refresh them at boot.
update_settings_entry() {
  # No Binder activity service exists during direct startup. Android's boot
  # receiver refreshes these rows when the framework is eventually started.
  [ "${A36_DIRECT_BOOT:-0}" != 1 ] || return 0
  timeout -k 1 2 /system/bin/cmd activity broadcast --user 0 -a "$1.UPDATE_SETTINGS" -n "$1/.BootReceiver" \
    >/dev/null 2>&1 || true
}

# Boot decision/watch helpers are sourced with the image libraries below.

# RACORE:<32 hex id> names a private, atomically published two-line request.
# Keep paths out of Android properties (91-byte value limit) and shell programs.
retroarch_error() {
  log "RetroArch (dArkOSen): $*"
  setprop sys.andr36oid.subsystem.launch_error "$1" 2>/dev/null
  return 1
}
read_retroarch_request() {
  local token="$1" file extra
  case "$token" in ''|*[!0-9a-f]*) retroarch_error "Invalid RetroArch request."; return 1 ;; esac
  [ "${#token}" = 32 ] || { retroarch_error "Invalid RetroArch request."; return 1; }
  file="${A36_RA_REQUESTS:-/data/user/0/org.andr36oid.subsystemsetup/files}/ra-$token.request"
  RA_CORE=; RA_ROM=; extra=
  if ! {
    IFS= read -r RA_CORE && IFS= read -r RA_ROM && ! IFS= read -r extra
  } < "$file"; then
    rm -f "$file"
    retroarch_error "Invalid RetroArch request."; return 1
  fi
  rm -f "$file"
  case "$RA_CORE" in ''|*[!a-zA-Z0-9_]*) retroarch_error "Invalid RetroArch core."; return 1 ;; esac
  [ "${#RA_CORE}" -le 64 ] && [ -n "$RA_ROM" ] && [ -z "$extra" ] || {
    retroarch_error "Invalid RetroArch request."; return 1;
  }
  [ "$(getprop persist.andr36oid.subsystem.daijishou_cores)" = 1 ] || {
    retroarch_error "Enable Daijishou game system cores in subsystem settings first."; return 1;
  }
}
map_retroarch_rom() {
  local source guest alias rel resolved path="$RA_ROM" best=0 chosen= translated= length
  # Never let a relative component escape the shared games volume.
  case "$path/" in *'/../'*|*'/./'*|*'//'*) return 1 ;; esac
  while IFS="$(printf '\t')" read -r source guest; do
    case "$source" in
      /data/media/0|/data/media/0/*) alias="/storage/emulated/0${source#/data/media/0}" ;;
      /mnt/media_rw/*) alias="/storage/${source#/mnt/media_rw/}" ;;
      *) continue ;;
    esac
    case "$path" in
      "$source"/*) rel=${path#"$source"/}; length=${#source} ;;
      "$alias"/*) rel=${path#"$alias"/}; length=${#alias} ;;
      "$guest"/*) rel=${path#"$guest"/}; length=${#guest} ;;
      *) continue ;;
    esac
    [ "$length" -gt "$best" ] || continue
    chosen=$guest; best=$length; translated=$guest/$rel
  done < "$STATE/roms-map"
  [ -n "$chosen" ] || return 1
  resolved=$(root_path "$ROOT" "$translated") || return 1
  case "$resolved" in "$ROOT$chosen"/*) ;; *) return 1 ;; esac
  [ -f "$resolved" ] || return 1
  # A child mapping may hide the old parent's game at the same name.
  case "$path" in
    /mnt/media_rw/*|/storage/*|/data/media/0/*)
      while IFS="$(printf '\t')" read -r source guest; do
        case "$translated" in "$guest"/*)
          case "$guest" in "$chosen"/*) return 1 ;; esac ;;
        esac
      done < "$STATE/roms-map" ;;
  esac
  RA_ROM="$translated"
}
resolve_retroarch_target() {
  local dir resolved
  [ "$(getprop persist.andr36oid.subsystem.daijishou_cores)" = 1 ] || {
    retroarch_error "Enable Daijishou game system cores in subsystem settings first."; return 1;
  }
  root_file "$ROOT" "$arg" || {
    command -v attempt_call >/dev/null && attempt_call fail core_missing
    retroarch_error "The game system's RetroArch is missing. Choose the Android RetroArch player."; return 1;
  }
  RA_LIBRARY=
  # Verified reference location first; also support images installing under /opt.
  for dir in /home/ark/.config/retroarch/cores /opt/retroarch/cores; do
    resolved=$(root_path "$ROOT" "$dir/${RA_CORE}_libretro.so") || continue
    [ -f "$resolved" ] && [ -r "$resolved" ] || continue
    RA_LIBRARY="$dir/${RA_CORE}_libretro.so"; break
  done
  [ -n "$RA_LIBRARY" ] || {
    log "requested Linux core not found: $RA_CORE"
    command -v attempt_call >/dev/null && attempt_call fail core_missing
    retroarch_error "The game system's core is missing. Choose the Android RetroArch player."; return 1;
  }
  map_retroarch_rom || {
    log "ROM is not on a shared games volume or is missing: $RA_ROM"
    command -v attempt_call >/dev/null && attempt_call fail rom_missing
    retroarch_error "ROM is missing or not shared with the game system. Choose the Android player."; return 1;
  }
}

# The launcher knows the storage root. Compare it to broker-owned mappings,
# never use the supplied text as a path. Legacy callers only have a basename.
select_port_root() {
  local source target origin candidate selected= name=${arg#/roms/ports/}
  PORT_ROOT=
  if [ -z "${PORT_SOURCE:-}" ]; then
    root_file "$ROOT" "$arg" && return 0
    root_file "$ROOT" "$arg.sh" && return 0
  fi
  while IFS="$(printf '\t')" read -r source target; do
    case "$target" in /roms|/roms[2-9]|/roms[1-9][0-9]) ;; *) continue ;; esac
    if [ -n "${PORT_SOURCE:-}" ]; then
      case "$source" in
        /mnt/media_rw/*) origin=${source#/mnt/media_rw/} ;;
        /data/media/0|/data/media/0/*) origin=emulated/${source#/data/media/} ;;
        *) continue ;;
      esac
      [ "$PORT_SOURCE" = "$origin" ] || continue
      [ "$target" != /roms ] || return 0
    fi
    [ "$target" != /roms ] || continue
    candidate="$target/ports/$name"
    root_file "$ROOT" "$candidate" || root_file "$ROOT" "$candidate.sh" || continue
    if [ -n "$selected" ]; then
      log "port name present on multiple games volumes"
      return 1
    fi
    selected=$target
    [ -z "${PORT_SOURCE:-}" ] || break
  done < "$STATE/roms-map"
  if [ -z "$selected" ]; then
    [ -z "${PORT_SOURCE:-}" ] && return 0
    log "port missing from selected games volume"
    return 1
  fi
  PORT_ROOT=$selected
  CONFINE=$selected/ports
  arg=$CONFINE/$name
  log "port source: $PORT_ROOT"
}

resolve_run_target() {
  local c resolved
  if [ -n "${RA_REQUEST:-}" ]; then resolve_retroarch_target; return $?; fi
  if [ "${IS_PM:-0}" = 1 ]; then
    # A fresh system has only dArkOS's offline installer (no network needed); running
    # it installs PortMaster, the next start opens PortMaster itself.
    for c in /roms/tools/PortMaster.sh /roms/tools/PortMaster/PortMaster.sh /usr/bin/portmaster \
        /roms/tools/Install.PortMaster.sh; do
      root_file "$ROOT" "$c" && { arg="$c"; break; }
    done
    root_file "$ROOT" "$arg" || {
      log "launch target missing: PortMaster (no PortMaster or Install.PortMaster.sh in /roms/tools)"
      command -v attempt_call >/dev/null && attempt_call fail portmaster_missing
      setprop sys.andr36oid.subsystem.launch_error "PortMaster is not installed in this game system." 2>/dev/null
      return 1
    }
  elif [ "${IS_TOOL:-0}" != 1 ]; then
    # A port installed since prestaging may have no entry in the private
    # view yet. Refresh using the same ownership rules as cold provisioning.
    if [ "${WARM_STAGE:-0}" = 1 ] && [ "${CONFINE:-}" = /roms/ports ] &&
       [ -n "${CONTAINER_CONTENT:-}" ] &&
       ! root_file "$ROOT" "$arg" && ! root_file "$ROOT" "$arg.sh"; then
      container_refresh_content || return 1
    fi
    if [ "${CONFINE:-}" = /roms/ports ] && [ -s "$STATE/roms-map" ]; then
      select_port_root || {
        command -v attempt_call >/dev/null && attempt_call fail port_missing
        return 1
      }
    fi
    # Daijishou strips the .sh from port names; resolve it after binding the card.
    # Tools (TOOL: namespace) and PortMaster carry their exact target already and
    # are resolved only where they live - never falling back to /roms/ports.
    if ! root_file "$ROOT" "$arg" && root_file "$ROOT" "$arg.sh"; then arg="$arg.sh"; fi
  fi
  root_file "$ROOT" "$arg" || {
    log "launch target missing: $arg"
    # The first cause wins: name what is missing instead of the generic "stopped while starting".
    if command -v attempt_call >/dev/null; then
      case "${IS_TOOL:-0}:${CONFINE:-}" in
        1:*|*:/roms/tools) attempt_call fail tool_missing ;;
        *:/roms/ports) attempt_call fail port_missing ;;
        *) attempt_call fail missing_frontend ;;
      esac
    fi
    return 1
  }
  # Confine card-sourced targets to their directory even after symlink/.. resolution,
  # mirroring the RetroArch ROM/core guard: a value from a property plus the
  # user-writable games card must not resolve out of /roms/tools or /roms/ports.
  if [ -n "${CONFINE:-}" ]; then
    resolved=$(root_path "$ROOT" "$arg") || { log "cannot resolve launch target: $arg"; return 1; }
    case "$resolved" in
      "$ROOT$CONFINE"/*) ;;
      "$ROOT/run/andr36oid-shared-roms/ports/"*) [ "$CONFINE" = /roms/ports ] || return 1 ;;
      *) log "launch target escapes $CONFINE: $arg"; return 1 ;;
    esac
  fi
}

# BEGIN general-purpose Linux (desktop) role
# An image that marks itself with role=desktop in /etc/andr36oid-linux is a
# normal Linux system. Full screen runs its fixed desktop entry under the same
# supervisor and handoff as a port; its own init (systemd) runs only when the
# container is set to the background kind. Images without the marker are
# unchanged.
DESKTOP_SESSION=/usr/libexec/andr36oid-desktop/session
desktop_role() {
  local marker
  root_file "$1" /etc/andr36oid-linux || return 1
  marker=$(root_path "$1" /etc/andr36oid-linux) || return 1
  grep -qx 'role=desktop' "$marker"
}
prepare_desktop_session() {
  local rotation
  if [ "${A36_DIRECT_BOOT:-0}" = 1 ]; then log 'The Debian desktop opens from Android only.'; return 2; fi
  if [ "$cmd" != start ] || [ -n "${RA_REQUEST:-}" ]; then
    log 'This container opens its desktop only, not ports, tools or RetroArch.'; return 2
  fi
  [ "$HANDOFF" = 1 ] || { log 'The desktop needs the screen; a no-handoff start is refused.'; return 2; }
  root_file "$ROOT" "$DESKTOP_SESSION" || { log "desktop entry missing: $DESKTOP_SESSION"; return 1; }
  cmd=run; arg=$DESKTOP_SESSION; CONFINE=; IS_PM=0; IS_TOOL=0
  # Same panel rotation rule as the leave menu.
  rotation=$(getprop ro.surface_flinger.primary_display_orientation)
  case "$rotation" in
    ORIENTATION_90) rotation=90;; ORIENTATION_180) rotation=180;; ORIENTATION_270) rotation=270;;
    ORIENTATION_0) rotation=0;; *) rotation=$(getprop ro.sf.hwrotation);;
  esac
  case "$rotation" in 0|90|180|270) :;; *) rotation=0;; esac
  A36_DISPLAY_ROTATION=$rotation
  export A36_DISPLAY_ROTATION
  log "desktop: $arg (rotation $rotation)"
}
# END general-purpose Linux (desktop) role

# Freeze the validated game-exit policy for the next guest invocation. Values
# stay below the independent four-second return and never affect Fn emergency.
prepare_exit_hold_policy() {
  A36_EXIT_HOLD_MS=$(getprop persist.andr36oid.subsystem.exit_hold_ms)
  case "$A36_EXIT_HOLD_MS" in 1200|2000|3000|4000|5000|6000) ;; *) A36_EXIT_HOLD_MS=1200 ;; esac
  export A36_EXIT_HOLD_MS
}

write_shared_retroarch_saves() {
  # These are the Android RetroArch defaults, applied only to the Linux player
  # selected from the launcher. Both sides see the ROM's existing card folder.
  # Write into the session tmpfs, leaving the guest's own configuration intact.
  local tmp path="$ROOT/run/.andr36oid-retroarch-saves.cfg"
  tmp=$(mktemp "$ROOT/run/.andr36oid-retroarch-saves.XXXXXX") || return 1
  if cat > "$tmp" <<'EOF'
savefiles_in_content_dir = "true"
savestates_in_content_dir = "true"
sort_savefiles_enable = "false"
sort_savestates_enable = "false"
sort_savefiles_by_content_enable = "false"
sort_savestates_by_content_enable = "false"
config_save_on_exit = "false"
EOF
  then
    chmod 0644 "$tmp" && mv -f "$tmp" "$path" && return 0
  fi
  rm -f "$tmp"
  return 1
}

# The DavOS first-boot service is a physical SD installer. Only use the
# normal fullscreen frontend, never the missing-ES fallback to guest init.
davos_session_allowed() {
  # A renamed local image is recognised by its own /etc/hostname.
  davos_rootfs || return 0
  [ "$HANDOFF" = 1 ] && [ "$SESSION_MODE" = wrapper ] && find_es "$ROOT"
}
run_session() {
  case "$cmd" in
    start)
      davos_session_allowed || { log 'DavOS requires fullscreen EmulationStation, refusing guest init'; return 1; }
      PORTS_MAYBE_CHANGED=1
      if [ "$HANDOFF" = 0 ] && has_init "$ROOT"; then
        run_session_payload boot_subsystem_session
      elif ! find_es "$ROOT"; then
        run_session_payload boot_subsystem_session
      else
        case "$SESSION_MODE" in
          systemd) run_session_payload boot_subsystem_session ;;
          wrapper) run_es_wrapper ;;
          bare)
            root_file "$ROOT" /usr/bin/emulationstation/emulationstation && ES=/usr/bin/emulationstation/emulationstation
            start_hotkeys
            run_session_payload run_in_subsystem "$ES" ;;
          *) log "invalid session mode: $SESSION_MODE"; return 2 ;;
        esac
      fi ;;
    run)
      if [ -n "${RA_REQUEST:-}" ]; then
        write_shared_retroarch_saves || { log "could not prepare shared RetroArch saves"; return 1; }
        log "launch RetroArch core=$RA_LIBRARY ROM=$RA_ROM (log -> $SESSION_OUT)"
        run_session_payload run_in_subsystem "$arg" -L "$RA_LIBRARY" \
          --appendconfig /run/.andr36oid-retroarch-saves.cfg "$RA_ROM"
        return $?
      fi
      PORTS_MAYBE_CHANGED=1
      log "launch port $arg (log -> $SESSION_OUT)"
      run_session_payload run_in_subsystem /bin/sh -c '
        cd "$(dirname "$1")" || exit 1
        exec "$1"
      ' subsystem-port "$arg" ;;
  esac
}

# The session is busy during preparation too. Record the first boot only after
# setup succeeds and the frontend binary is running inside this rootfs.
mark_frontend_booted() {
  FRONTEND_CONFIRMED=0
  if [ ! -f "$STATE/levels.brightness.ready" ] && [ ! -f "$STATE/session.cpu-boost" ] &&
     [ -z "${AUTO_BOOT_TOKEN:-}" ]; then
    if [ -z "$(getprop "$BOOT_ERROR_PROP")" ]; then
      [ "$cmd" = start ] || return 0
      [ "$(getprop persist.andr36oid.subsystem.booted)" != 1 ] || return 0
    fi
  fi
  local stamp boot deadline
  stamp=$(process_start_time "$SESSION_PID") || { cpu_transition_end "worker exited"; return $?; }
  boot=$(cat /proc/sys/kernel/random/boot_id)
  deadline=$(( $(session_uptime_seconds) + 60 ))
  while recorded_process_alive "$SESSION_PID" "$stamp" "$boot"; do
    # Native /proc traversal avoids hundreds of shell forks per readiness pass.
    # It checks the process's actual root and executable, as the old loop did.
    if "$SUPPORT" frontend-pid "$ROOT" "$cmd" >/dev/null; then
      [ "$cmd" != start ] || setprop persist.andr36oid.subsystem.booted 1
      if [ "${A36_DIRECT_BOOT:-0}" = 1 ]; then
        # A live process alone is not a visible, usable guest. The baseline was
        # sampled after the cover and before spawning any guest process.
        "$GUEST" --bounded-exec 65 -- "$GUEST" --wait-guest-frame "$DIRECT_FRAME_BASELINE" 60000 || return 1
        recorded_process_alive "$SESSION_PID" "$stamp" "$boot" || return 1
        publish direct_frame 1 || return 1
      fi
      FRONTEND_CONFIRMED=1
      cpu_transition_end frontend || return 1
      levels_frontend_visible || log "levels: no visible brightness sample, keeping Android brightness"
      return 0
    fi
    if [ "$(session_uptime_seconds)" -ge "$deadline" ]; then
      cpu_transition_end "frontend readiness timeout" || return 1
      [ -z "${AUTO_BOOT_TOKEN:-}" ] || return 1
      return 0
    fi
    sleep 1
  done
  cpu_transition_end "worker exited"
}

# shellcheck source=andr36oid-images.sh
. "${A36_IMAGES_LIB:-/system/etc/andr36oid-images.sh}"
# shellcheck source=andr36oid-release.sh
. "${A36_RELEASE_LIB:-/system/etc/andr36oid-release.sh}"
# shellcheck source=andr36oid-prepared.sh
. "${A36_PREPARED_LIB:-/system/etc/andr36oid-prepared.sh}"
# shellcheck source=andr36oid-guest.sh
. "${A36_GUEST_LIB:-/system/etc/andr36oid-guest.sh}"
. "${A36_LEVELS_LIB:-/system/etc/andr36oid-levels.sh}"
# shellcheck source=andr36oid-update.sh
. "${A36_UPDATE_LIB:-/system/etc/andr36oid-update.sh}"
. "${A36_BOOT_LIB:-/system/etc/andr36oid-boot.sh}"
. "${A36_CONTAINERS_LIB:-/system/etc/andr36oid-containers.sh}"
. "${A36_BACKGROUND_LIB:-/system/etc/andr36oid-container-catalog.sh}"
if [ -r "${A36_CONTAINER_REMOVE_LIB:-/system/etc/andr36oid-container-remove.sh}" ]; then
  . "${A36_CONTAINER_REMOVE_LIB:-/system/etc/andr36oid-container-remove.sh}"
fi
. "${A36_DIRECT_LIB:-/system/etc/andr36oid-direct.sh}"
. "${A36_ATTEMPTS_LIB:-/system/etc/andr36oid-attempts.sh}"
if [ -r "${A36_MUSTARDOS_LIB:-/system/etc/andr36oid-mustardos.sh}" ]; then
  . "${A36_MUSTARDOS_LIB:-/system/etc/andr36oid-mustardos.sh}"
fi
A36_DIRECT_BOOT=$(prop direct)
[ "$A36_DIRECT_BOOT" = 1 ] || A36_DIRECT_BOOT=0
export A36_DIRECT_BOOT

# Drops every start asked for until now. init is told as well: its note of one may still be on the way.
take_start() {
  publish run_taken 1; publish run_wanted ""
  # Only its own request, as in select-prop: a choice made in this second must survive.
  [ "$(prop request)" != run ] || publish request ""
}
cmd=${1:-start}; arg=${2:-}
case "$cmd" in
  mounts-prop) mount_api; exit $? ;;
  native-root)
    native_root; exit $? ;;
  background-import) background_import_cli "$arg" "${3:-other}" "${4:-}" "${5:-${arg##*/}}"; exit $? ;;
  background-set) background_set_cli "$arg" "${3:-}" "${4:-}"; exit $? ;;
  background-boot) background_boot; exit $? ;;
  background-start) A36_HISTORY_TRIGGER=adb background_start "$arg"; exit $? ;;
  background-status) background_raw_status "$arg"; exit $? ;;
  background-stop) background_exec stop "$arg"; exit $? ;;
  background-shell) valid_id "$arg" || exit 2; background_exec shell "$arg"; exit $? ;;
  direct-prepare) direct_prepare; exit $? ;;
  container-seed-worker) container_seed_worker "$arg" "${3:-}"; exit $? ;;
  container-inventory-worker) container_inventory_worker "$arg" "${3:-}"; exit $? ;;
  cancel-release-prop) cancel_release "$(prop rel_cancel_dispatch_job)"; exit 0 ;;
  select-prop)
    # Only its own request: a start asked for right after the choice, in the second this script
    # needs to load, was wiped with it and nothing happened (BigNug 2026-12-22).
    [ "$(prop request)" != select ] || publish request ""
    edit_token=$(prop container_edit)
    publish container_edit ""
    if [ -n "$edit_token" ]; then
      container_edit_request "$edit_token" || { publish select_error failed; operation_done failed; exit 1; }
    else
      select_image || { publish select_error failed; operation_done failed; exit 1; }
    fi
    exit 0 ;;
  install-release-prop)
    job=$(prop rel_dispatch_job); request=$(prop rel_dispatch_request)
    valid_job "$job" || exit 2
    case "$request" in ''|.*|*[!a-zA-Z0-9_.+-]*) exit 2;; esac
    acquire_waiting install-release "$job" || {
      publish rel_job "$job"; publish rel_error busy; publish rel_state failed
      publish rel_done_job "$job"; operation_done busy; exit 1
    }
    export A36_REL_LOCKED=1
    trap 'release_operation' EXIT
    exec "$SUPPORT" namespace /system/bin/sh "$0" install-release-worker "$job" "$request" 6<&6 7>&7 9>&9 ;;
  install-release-worker) install_release_worker "$arg" "${3:-}"; exit 0 ;;
  apply-release-partition-prop)
    job=$(prop rel_dispatch_job); pinned=$(prop rel_dispatch_source)
    valid_job "$job" && valid_id "$pinned" || exit 2
    acquire_waiting apply-release-to-partition "$job" || {
      publish rel_job "$job"; publish rel_error busy; publish rel_state failed
      publish rel_done_job "$job"; operation_done busy; exit 1
    }
    trap 'release_operation' EXIT
    exec "$SUPPORT" namespace /system/bin/sh "$0" apply-release-partition-worker "$job" "$pinned" 6<&6 7>&7 9>&9 ;;
  apply-release-partition-worker) apply_release_partition_worker "$arg" "${3:-}"; exit 0 ;;
  partition-finalize)
    [ "${A36_RELEASE_RETURNED:-0}" = 1 ] || exit 2
    case "$arg" in ''|*[!0-9]*) exit 2;; esac
    [ "${#arg}" -le 3 ] && [ "$arg" -le 255 ] || exit 2
    partition_shared_finish "$arg"; exit $? ;;
  release-finalize)
    [ "${A36_RELEASE_RETURNED:-0}" = 1 ] || exit 2
    case "$arg" in ''|*[!0-9]*) exit 2;; esac
    [ "${#arg}" -le 3 ] && [ "$arg" -le 255 ] || exit 2
    release_shared_finish "$arg"; exit $? ;;
  optimize-prop)
    job=$(prop opt_dispatch_job); pinned=$(prop opt_dispatch_source)
    valid_job "$job" && valid_id "$pinned" || exit 2
    # Evict in Android's shared namespace BEFORE making the worker private.
    # Keep both flocks across exec, so an idle stage cannot race this boundary.
    acquire_waiting optimize || { publish opt_reject_error busy; publish opt_reject_job "$job"; operation_done busy; exit 1; }
    export A36_OPT_LOCKED=1
    trap 'release_operation' EXIT
    exec "$SUPPORT" namespace /system/bin/sh "$0" optimize-worker "$job" "$pinned" 7>&7 9>&9 ;;
  optimize-worker) optimize_worker "$arg" "${3:-}"; exit 0 ;;
  unpack-prop)
    job=$(prop unp_dispatch_job); src=$(prop unp_dispatch_source)
    valid_job "$job" || exit 2
    case "$src" in ''|*/*|.*) exit 2 ;; esac
    primary=
    for d in /mnt/media_rw/*/subsystem/darkosen /mnt/media_rw/*/subsystem/*; do
      [ ! -L "$d" ] || continue
      [ -f "$d/$src" ] && { primary="$d/$src"; break; }
    done
    [ -n "$primary" ] || { publish opt_error selected_missing; publish opt_state failed; operation_done failed; exit 1; }
    unpack_worker "$job" "$primary"; exit 0 ;;
  unpack-worker) unpack_worker "$arg" "${3:-}"; exit 0 ;;
  boot-decision) boot_decision; exit 0 ;;
  boot-watch) boot_watch; exit $? ;;
  scan-prop)
    if [ "$(getprop sys.boot_completed)" = 1 ] &&
       { [ ! -d "$BOOT_GUARD" ] ||
         { [ "$(prop direct_exec_failed)" = 1 ] && [ ! -d "$BOOT_GUARD/exec-failure-recorded" ]; }; }; then
      boot_decision
    elif [ "$(getprop sys.boot_completed)" = 1 ]; then boot_scan_refresh
    else scan_images; fi
    # The UI may dispatch a start as soon as this clears. All scan/storage
    # locks are released first; never erase a newer request.
    [ "$(prop request)" != scan ] || publish request ""
    exit 0 ;;
  scan) scan_images; exit 0 ;;
  stop-prop)
    [ "$(getprop sys.andr36oid.subsystem.request)" = stop ] && setprop sys.andr36oid.subsystem.request ""
    rc=0; stop_session || rc=$?; operation_done "$rc"; exit "$rc" ;;
  stop) stop_session; exit $? ;;
  recover) recover_session "$arg"; exit $? ;;
  esthemes-prop) es_themes_request; exit $? ;;
  esthemes-worker) es_themes_worker "$arg" "${3:-}" "${4:-}" "${5:-}"; exit $? ;;
  launch-prop)
    req=$(getprop sys.andr36oid.subsystem.request)
    [ "$req" = run ] || [ "$(prop run_wanted)" = 1 ] || exit 0
    want=$(prop port)
    case "$want" in PRESTAGE|UNSTAGE)
      # Reads nothing else: the rest may already be that of a start, which has its own turn.
      take_start
      # A start sets its port before its request. take_start may have dropped it, so ask again.
      [ "$(prop port)" = "$want" ] || publish request run
      if [ "$want" = PRESTAGE ]; then prestage_command prestage; else prestage_command unstage; fi
      exit $? ;;
    esac
    container_launch_selection || { take_start; exit 2; }
    boot_autostart_capture
    PORT_SOURCE=$(getprop sys.andr36oid.subsystem.port_source)
    setprop sys.andr36oid.subsystem.port_source ""
    IMAGE=$(getprop sys.andr36oid.subsystem.rootfs)
    HANDOFF=$(getprop sys.andr36oid.subsystem.handoff); HANDOFF=${HANDOFF:-1}
    # After the reading: a start that came until here is the one that was read.
    take_start
    case "$want" in
      ES|OS|"") cmd=start ;;
      SETUP) cmd=setup; HANDOFF=0 ;;
      RA) cmd=run; arg=/opt/retroarch/bin/retroarch ;;
      RACORE:*) cmd=run; arg=/opt/retroarch/bin/retroarch; RA_REQUEST=${want#RACORE:}; RA_REQUEST=${RA_REQUEST:-invalid} ;;
      INIT) cmd=start; SESSION_MODE=systemd ;;
      PM) cmd=run; arg=/roms/tools/PortMaster.sh; IS_PM=1 ;;
      TOOL:*)
        cmd=run; rel=${want#TOOL:}
        case "/$rel/" in *'/../'*|*'/./'*|*'//'*) log "rejected unsafe tool name: $rel"; exit 2 ;; esac
        case "$rel" in
          PortMaster|PortMaster.sh) arg=/roms/tools/PortMaster.sh; IS_PM=1 ;;
          *) arg="/roms/tools/$rel"; IS_TOOL=1; CONFINE=/roms/tools ;;
        esac ;;
      /*) cmd=run; arg="$want" ;;
      *)
        case "/$want/" in *'/../'*|*'/./'*|*'//'*) log "rejected unsafe port name: $want"; exit 2 ;; esac
        cmd=run; arg="/roms/ports/$want"; CONFINE=/roms/ports ;;
    esac ;;
  prestage|unstage) prestage_command "$cmd"; exit $? ;;
  shutdown|shutdown-drained)
    case "$(getprop sys.powerctl)" in
      ""|reboot,userspace*) # Preserve the non-power vold shutdown path.
        [ "$cmd" = shutdown ] || exit 1
        background_shutdown || exit 1; FORCE_SHUTDOWN=1; FORCE_UNSTAGE=1; stop_session ;;
      *) shutdown_release "$cmd" ;;
    esac
    exit $? ;;
  start|run|setup) : ;;
  *) echo "usage: $0 start | run <port.sh> | stop | scan | boot-decision" >&2; exit 2 ;;
esac

attempt_session_begin
acquire_run || { log "another storage operation is running"; attempt_call fail storage_busy; attempt_finish 1; exit 1; }
if ! mkdir "$STATE/session.lock" 2>/dev/null; then
  if session_active || [ ! -f "$STATE/session.lock/pid" ]; then
    # These exits are before the EXIT trap is installed, so clear the operation
    # prop we just published or a stale "storage busy" sticks until the next op.
    log "session already running/preparing; ignoring launch"; release_operation; exit 1
  fi
  recover_session "$(cat "$STATE/session.lock/pid")"
  mkdir "$STATE/session.lock" 2>/dev/null || { release_operation; exit 1; }
fi
printf '%s\n' "$$" > "$STATE/session.lock/pid"
cat /proc/sys/kernel/random/boot_id > "$STATE/session.lock/boot_id"
process_start_time "$$" > "$STATE/session.lock/start_time"
SESSION_OWNED=1
rm -f "$STATE/session.restore-complete" "$STATE/direct.power"
trap 'finish_session $?' EXIT
# Once is enough: an exit from a second signal would leave finish_session in the middle.
trap 'trap : INT TERM HUP; SESSION_USER_EXIT=1; boot_user_exit; exit 130' INT
trap 'trap : INT TERM HUP; SESSION_USER_EXIT=1; boot_user_exit; exit 143' TERM
trap 'trap : INT TERM HUP; exit 129' HUP
levels_reset || exit 1
phase_now; ENTRY_HISTORY_BEFORE=$PHASE_NOW
history_begin
phase_now; ENTRY_HISTORY_AFTER=$PHASE_NOW
if [ "$ROTATE_LOGS" = 1 ]; then : > "$LOG"; fi
chmod 0644 "$LOG" 2>/dev/null
SESSION_OUT="$STATE/session.out"
start_live_log || exit 1
setprop sys.andr36oid.subsystem.provisioning "" 2>/dev/null
setprop sys.andr36oid.subsystem.session running
setprop sys.andr36oid.subsystem.launch_error ""
[ -z "${RA_REQUEST:-}" ] || { read_retroarch_request "$RA_REQUEST" || exit 1; }
log "subsystem $cmd arg=$arg handoff=$HANDOFF image=${IMAGE:-default}"
log "timing: broker entered boot_s=$BROKER_ENTER_UPTIME history_ms=$((ENTRY_HISTORY_AFTER-ENTRY_HISTORY_BEFORE)) launch_log_ms=$(phase_clock)"
case "$HANDOFF" in 0|1) : ;; *) log "handoff must be 0 or 1"; exit 2 ;; esac
case "$IMAGE" in ''|/*) : ;; *) log "rootfs image path must be absolute"; exit 2 ;; esac
SESSION_MUTED=$(getprop persist.andr36oid.subsystem.mute 2>/dev/null)
[ "$SESSION_MUTED" = 1 ] || SESSION_MUTED=0
arm_guardian
direct_begin_session || { attempt_call fail screen_unavailable; exit 1; }
# Full speed from here on, not only once Android stops: mounting is hundreds of short processes, which the
# governor answers with a low clock (R36XX: 17.0 -> 14.6 s). A start that ends early gives it back in restore_android.
[ "${A36_DIRECT_BOOT:-0}" = 1 ] || cpu_transition_begin entry
phase stage stage_mounts || { log "cannot prepare eligible rootfs"; exit 1; }
[ "$cmd" != setup ] || exit 0
if desktop_role "$ROOT"; then prepare_desktop_session || exit $?; fi
# A direct RetroArch core launch does not start EmulationStation or consult its
# lists. Merge the quiet guest's lists on return, under the same storage lock.
[ -n "${RA_REQUEST:-}" ] || phase entry-gamelists settle_session_gamelists entry
eligible_rootfs "$ROOT" || { log "rootfs has no init or launch target"; exit 1; }
[ "$cmd" != run ] || resolve_run_target || exit 1
if [ "${WARM_STAGE:-0}" = 1 ]; then
  start_session_console || exit 1
  phase network-refresh prepare_network || exit 1
fi
# BEGIN session admission
phase policy prepare_session_policy || exit 1
if [ -z "$IMAGE" ] && ! phase native-probe "$GUEST" --probe; then
  log "native input ABI unavailable: install the matching andr36oid kernel"; exit 1
fi
phase hardware-snapshot prepare_guest_hardware || exit 1
if [ "$cmd" = start ] && [ "$HANDOFF" = 1 ] && [ -s "$STATE/levels.backlight" ]; then
  : > "$STATE/levels.brightness.ready" || exit 1
fi
if [ "$HANDOFF" = 1 ]; then phase handoff handoff || exit 1; else log "no handoff: Android stays up; display devices hidden"; fi
# Android is down: a start noted until now is a second press for this one, not a wish for after it.
[ "$HANDOFF" != 1 ] || take_start
levels_restore_backlight || { log "levels: could not seed guest backlight"; exit 1; }
# Each policy owns its codec writes in a recoverable worker.
phase audio-admission start_audio_route_guard || exit 1
phase mute-admission start_mute_guard || exit 1
# Wait on a child so TERM interrupts wait immediately, including while init runs.
prepare_exit_hold_policy
attempt_call step 5 begin starting
if [ "${A36_DIRECT_BOOT:-0}" = 1 ]; then
  publish direct_frame 0 || exit 1
  DIRECT_FRAME_BASELINE=$("$GUEST" --bounded-exec 5 -- "$GUEST" --frame-baseline) || { attempt_call fail screen_unavailable; exit 1; }
elif [ "$DID_HANDOFF" = 1 ]; then
  : > "$STATE/session.handoff" || exit 1
fi
run_session_worker & SESSION_PID=$!
record_session_worker runner "$SESSION_PID" || exit 1
mark_frontend_booted || { attempt_call fail picture_timeout; exit 1; }
attempt_call step 5 end ok
attempt_call running
boot_autostart_running || exit 1
wait "$SESSION_PID"; session_rc=$?
trap : INT TERM HUP
# It was up and then ended: the player left it, whatever the exit code (143 after Start+Select in
# a port, 137 after the power menu of MustardOS). That is no failed start.
if [ "$session_rc" != 0 ] && [ ! -f "$ROOT/run/.a36-session-failed" ] &&
   { [ "${FRONTEND_CONFIRMED:-0}" = 1 ] || [ -f "$ROOT/run/.a36-session-exit" ]; }; then SESSION_USER_EXIT=1; fi
exit "$session_rc"
