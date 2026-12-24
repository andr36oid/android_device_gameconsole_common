#!/system/bin/sh
# MustardOS (the unofficial R36S/R35S port, laurorual/MustardOS-R36S-port) as a
# full-screen system. Sourced by andr36oid-subsystem.sh.
#
# The port is a whole card image for its own kernel (4.4.189): BusyBox init and
# /etc/init.d scripts that mount its own card partitions, check the device tree
# model of its one test console, run Wi-Fi and udev themselves, update their
# own partition and suspend through /sys/power. Here it runs from a read-only
# EROFS lower with a writable overlay, on our kernel, with no block devices, a
# read-only /sys and no network or reboot capability. Before its init boots,
# this writes a small set of replacements into the overlay (never the lower):
#   - S89muos-data: no card partitions; /userdata is a folder of the overlay,
#     the games card (/roms) appears at /mnt/sdcard/ROMS, with a second card
#     too: MustardOS keeps saves, history and favourites under that path;
#     the first start's Install has no card to format and only ends the setup;
#   - the model check: the port's model string is bound over the DT model
#     file inside the guest only;
#   - udev, sysctl, klogd and the port's own Wi-Fi/SSH are not started
#     (Android owns the network; udev cannot work in the container);
#   - muos-suspend asks the broker for a real suspend (as the systemctl shim
#     does for the dArkOS family), poweroff/reboot/halt leave the session;
#   - muos-update is a stub: updates come as a new EROFS release;
#   - chrt runs its command unchanged: the session may not raise real-time
#     priorities, and the port's PipeWire start ended there (no sound, and
#     16 s of retries at boot);
#   - input devices that appear while it runs get their nodes from the broker
#     (mustardos_input_tick), since the guest may not create device nodes.
# Every replaced file carries the marker line below and is rewritten each start.

MUSTARDOS_MARK='# andr36oid subsystem adapter for MustardOS (written by the broker)'
MUSTARDOS_MODEL='R36S-V12 2023-08-18 Panel 0'

# The port's own layout, so a user-unpacked image of it is recognised too.
mustardos_rootfs() {
  root_file "$ROOT" /etc/init.d/S89muos-data &&
    root_file "$ROOT" /etc/init.d/S99muos-ui &&
    root_file "$ROOT" /usr/libexec/muos-suspend &&
    root_file "$ROOT" /opt/muos/frontend/muxfrontend
}

# Write a guest file through the overlay. A symlink in the lower (busybox
# applets) is removed first, so the overlay holds a plain file.
mustardos_write() {
  local dst mode
  dst="$ROOT$1"; mode=$2
  [ -d "${dst%/*}" ] || return 1
  if [ -L "$dst" ] || [ -e "$dst" ]; then rm -f "$dst" || return 1; fi
  cat > "$dst" || return 1
  chmod "$mode" "$dst"
}

# muos-rc runs only executable S??* scripts; a service is left out by its mode.
mustardos_disable() {
  local s
  for s in "$@"; do
    [ -f "$ROOT/etc/init.d/$s" ] || continue
    chmod 0644 "$ROOT/etc/init.d/$s" || return 1
  done
}

# The port's themes and layouts are 640x480 only; it has no other screens.
mustardos_panel_ok() {
  local modes mode
  for modes in /sys/class/drm/card0-*/modes; do
    [ -r "$modes" ] || continue
    read -r mode < "$modes" || continue
    [ -n "$mode" ] || continue
    [ "$mode" = 640x480 ] && return 0
    log "MustardOS: screen is $mode; the port supports 640x480 only"
    return 1
  done
  log "MustardOS: could not read the screen mode"
  return 1
}

# PipeWire names the speaker node from udev's ID_PATH (the port expects
# alsa_output.platform-rk817-sound.playback.0.0). udevd cannot run here, so
# seed the database entries the sound cards would have, as prime_udev does
# for joysticks.
mustardos_seed_sound() {
  local card dev name devnum node n=0
  mkdir -p "$ROOT/run/udev/data" || return 0
  for card in /sys/class/sound/card[0-9]*; do
    [ -e "$card/device" ] || continue
    dev=$(readlink -f "$card/device") || continue
    name=${dev##*/}
    case "$dev" in /sys/devices/platform/*) ;; *) continue ;; esac
    printf 'I:1\nE:ID_PATH=platform-%s\nE:ID_PATH_TAG=platform-%s\nE:SOUND_INITIALIZED=1\nV:1\n' \
      "$name" "$(printf '%s' "$name" | tr -c 'A-Za-z0-9_\n' '_')" > "$ROOT/run/udev/data/+sound:${card##*/}" || continue
    for node in /sys/class/sound/"${card##*/}"/controlC* /sys/class/sound/"${card##*/}"/pcmC*; do
      [ -r "$node/dev" ] || continue
      devnum=$(cat "$node/dev") || continue
      printf 'I:1\nE:ID_PATH=platform-%s\nV:1\n' "$name" > "$ROOT/run/udev/data/c$devnum" || continue
    done
    n=$((n+1))
  done
  log "MustardOS: seeded udev entries for $n sound card(s)"
}

# The EE family keeps the same GO pad but uses an ADC volume ladder.
# muinput's clone profile expects rk29-keypad, not our adc-keys. A genuine
# keyboard always wins. Ignore USB and virtual devices posing as the ladder.
mustardos_volume_source() {
  local inputs=$1 platform=$2 f name pad= source=
  for f in "$inputs"/event*; do
    read -r name < "$f/device/name" 2>/dev/null || continue
    case "$name" in
      odroidgo3-keys) return 0 ;;
      "GO-Super Gamepad") pad=1 ;;
      adc-keys)
        case "$(readlink -f "$f")" in
          "$platform"/adc-keys/input/*) source=/dev/input/${f##*/} ;;
        esac ;;
    esac
  done
  if [ -n "$pad" ] && [ -n "$source" ]; then printf '%s\n' "$source"; fi
}

mustardos_device_config() {
  local cfg max
  cfg="$ROOT/opt/muos/device/config"
  [ -d "$cfg" ] || return 1
  # Brightness is kept in panel units up to screen/bright (160 on the port's
  # panel); use this console's own maximum.
  if [ -r /sys/class/backlight/backlight/max_brightness ]; then
    read -r max < /sys/class/backlight/backlight/max_brightness
    case "$max" in ''|*[!0-9]*|0) ;; *) printf '%s\n' "$max" > "$cfg/screen/bright" || return 1 ;; esac
  else
    log "MustardOS: warning: no /sys/class/backlight/backlight on this kernel"
  fi
  # The games card is the second card; the port's storage.sh sees it mounted.
  printf '1\n' > "$cfg/storage/sdcard/active" || return 1
  [ -r /sys/class/power_supply/battery/capacity ] ||
    log "MustardOS: warning: no /sys/class/power_supply/battery; the battery reads as empty"
  return 0
}

# The games view hides the image's /roms/ports/PortMaster link. Provide
# the first lookup used by ports instead, before S85 can remount root ro.
# Keep the alias in the guest overlay, never in a card's tools folder.
mustardos_portmaster_tools() {
  local dir link
  for dir in "$ROOT/opt" "$ROOT/opt/system" "$ROOT/opt/system/Tools"; do
    [ ! -L "$dir" ] && ! mounted_at "$dir" || return 1
    [ -d "$dir" ] || mkdir "$dir" || return 1
  done
  link="$dir/PortMaster"
  [ ! -L "$link" ] && [ ! -e "$link" ] || return 0
  ln -s ../../../mnt/mmc/MUOS/PortMaster "$link"
}

mustardos_prepare() {
  mustardos_rootfs || return 0
  log "MustardOS: preparing the port's init for this kernel"
  [ "$HANDOFF" = 1 ] || { log "MustardOS: needs the screen (handoff)"; return 1; }
  mustardos_panel_ok || return 1
  # It starts with a volume (100) and a brightness of its own. Android keeps
  # what it had: nothing is read back when the session ends.
  : > "$STATE/levels.sampled" || return 1

  printf '%s\0' "$MUSTARDOS_MODEL" > "$ROOT/run/andr36oid-model" || return 1
  printf 'fstype=%s\n' overlay | mustardos_write /etc/default/muos-storage 0644 || return 1

  mustardos_write /etc/init.d/S89muos-data 0755 <<EOF || return 1
#!/bin/sh
$MUSTARDOS_MARK
# No card partitions in the container: /userdata is a folder of the overlay,
# /boot stays empty. Both canonical game roots remain available.
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
case "\${1:-}" in
 start)
    mkdir -p /userdata/MUOS/log /userdata/ROMS /boot
    # The port's runtime views (settings, volume, core assignments) need
    # /userdata to be a mount, as its card partition is on the console.
    grep -q ' /userdata ' /proc/mounts || mount --bind /userdata /userdata || echo 'data: /userdata not a mount'
    if [ -r /run/andr36oid-model ] && ! grep -q ' /sys/firmware/devicetree/base/model ' /proc/mounts; then
        mount --bind /run/andr36oid-model /sys/firmware/devicetree/base/model || echo 'data: model not bound'
    fi
    # The first start's Install leaves a request to format the card here and
    # restarts. There is no card to format: only end the first-start setup.
    port=/userdata/MUOS/port
    if [ -f "\$port/install-storage" ]; then
        mkdir -p "\$port/config/boot" && printf '0\n' > "\$port/config/boot/factory_reset" &&
            rm -f "\$port/install-storage" && echo 'data: first-start setup done' ||
            echo 'data: first-start setup could not be ended'
        sync
    fi
    if [ -d /roms ] && ! grep -q ' /mnt/sdcard ' /proc/mounts; then
        mkdir -p /mnt/sdcard
        if mount -t tmpfs -o mode=0755,nosuid,nodev tmpfs /mnt/sdcard &&
            mkdir -p /mnt/sdcard/ROMS &&
            mount --rbind /roms /mnt/sdcard/ROMS; then
            # PortMaster writes scripts to ROMS/Ports but game data to
            # sibling ports. Only the former survives this tmpfs.
            for name in ports Ports; do
                path=/mnt/sdcard/ROMS/\$name
                [ ! -L "\$path" ] && [ -d "\$path" ] || continue
                ln -s "ROMS/\$name" /mnt/sdcard/ports || echo 'data: ports alias unavailable'
                break
            done
        else
            echo 'data: games card not shown'
        fi
    fi
    ;;
 stop)
    cp /run/muos-rc.log /userdata/MUOS/log/rc-last.log 2>/dev/null || :
    sync
    ;;
 status) [ -d /userdata/MUOS ] ;;
 *) echo 'Usage: S89muos-data start|stop|status' >&2; exit 2 ;;
esac
EOF

  mustardos_write /usr/libexec/muos-suspend 0755 <<EOF || return 1
#!/bin/sh
$MUSTARDOS_MARK
# Sleep: the broker suspends the SoC and wakes it on the power key.
run=/run/muos
mkdir -p "\$run"
exec 9>"\$run/suspend.lock"
flock -n 9 || exit 0
[ ! -e "\$run/recent_wake" ] || exit 0
: > "\$run/recent_wake"
trap '( sleep 6; rm -f "\$run/recent_wake" ) 9>&- &' EXIT
muted=\$(wpctl get-volume @DEFAULT_AUDIO_SINK@ 2>/dev/null | grep -c MUTED)
wpctl set-mute @DEFAULT_AUDIO_SINK@ 1 2>/dev/null
: > /run/.a36-session-sleep
n=0
while [ ! -e /run/.a36-sleeping ] && [ -e /run/.a36-session-sleep ] && [ "\$n" -lt 50 ]; do sleep 0.1; n=\$((n+1)); done
while [ -e /run/.a36-sleeping ]; do sleep 0.2; done
[ "\$muted" = 1 ] || wpctl set-mute @DEFAULT_AUDIO_SINK@ 0 2>/dev/null
exit 0
EOF

  local verb
  for verb in poweroff halt reboot; do
    mustardos_write "/sbin/$verb" 0755 <<EOF || return 1
#!/bin/sh
$MUSTARDOS_MARK
# Leave the system: stop the port's services, then end the session. The
# restart of the first start's Install only starts the services again.
[ ! -e /run/.a36-mustardos-leaving ] || exit 0
: > /run/.a36-mustardos-leaving
verb=$verb
if [ "\$verb" = reboot ] && [ -f /userdata/MUOS/port/install-storage ]; then
    setsid /bin/sh -c '/usr/libexec/muos-rc stop; /usr/libexec/muos-rc start
        rm -f /run/.a36-mustardos-leaving
        /etc/init.d/S99muos-ui status || : > /run/.a36-session-exit' < /dev/null > /dev/null 2>&1 &
    exit 0
fi
[ "\$verb" = reboot ] || printf '%s pid=%s parent=%s\n' "\$verb" "\$\$" "\$PPID" > /run/.a36-session-poweroff
setsid /bin/sh -c '/usr/libexec/muos-rc stop > /dev/null 2>&1; sync; : > /run/.a36-session-exit' < /dev/null > /dev/null 2>&1 &
exit 0
EOF
  done

  mustardos_write /usr/libexec/muos-update 0755 <<EOF || return 1
#!/bin/sh
$MUSTARDOS_MARK
# Updates of this system come from andr36oid as a new release, not from here.
case "\${1:-}" in
 auto|resume|check|list) exit 0 ;;
 *) echo 'Updates of MustardOS come from the andr36oid Linux systems screen.' >&2; exit 1 ;;
esac
EOF

  local chrt
  for chrt in /usr/bin/chrt /bin/chrt; do
    [ -e "$ROOT$chrt" ] || [ -L "$ROOT$chrt" ] || continue
    mustardos_write "$chrt" 0755 <<EOF || return 1
#!/bin/sh
$MUSTARDOS_MARK
# No real-time priorities in the session: run the command as it is.
while [ \$# -gt 0 ]; do
    case "\$1" in
     -p|--pid) exit 0 ;;
     -m|--max) exit 0 ;;
     -*) shift ;;
     *) break ;;
    esac
done
case "\$1" in ''|*[!0-9]*) ;; *) shift ;; esac
[ \$# -gt 0 ] || exit 0
exec "\$@"
EOF
  done

  mustardos_disable S02klogd S02sysctl S10udev S40network S41muos-network S50crond || return 1
  mustardos_device_config || return 1
  mustardos_seed_sound
  local volume
  volume=$(mustardos_volume_source /sys/class/input /sys/devices/platform)
  if [ -n "$volume" ]; then
    log "MustardOS: relaying $volume volume keys as odroidgo3-keys"
    /system/bin/andr36oid-mustard-volume "$volume" </dev/null >>"$LOG" 2>&1 &
  fi
  rm -f "$ROOT/run/.a36-mustardos-leaving"
  : > "$ROOT/run/.a36-input-follow" || return 1
  log "MustardOS: ready to boot"
  return 0
}

# Input devices that appear during the session: muinput's muOS-Keys, which the
# port's controls read, or a USB pad. udevd on the port's own kernel gives them
# a node; here the guest may not create device nodes, so the broker's session
# watcher does it, about three times a second, with builtins only while
# nothing changes. A node the guest removed itself stays removed while its
# device lasts: muinput hides the raw pad it reads that way, and SDL must not
# find the raw pad next to muOS-Keys.
MUSTARDOS_INPUTS=
MUSTARDOS_INPUTS_SEEN=0
mustardos_input_add() {
  local name=$1 dev=$2 sys=$3 later=$4 node path joy=0 j record
  node="$ROOT/dev/input/$name"
  [ -d "$ROOT/dev/input" ] || return 0
  if [ ! -c "$node" ]; then
    rm -f "$node"
    mknod -m 0666 "$node" c "${dev%%:*}" "${dev#*:}" || return 0
  fi
  record="$ROOT/run/udev/data/c$dev"
  # The stage's own entries (prime_udev) stay as they are.
  [ "$later" = 1 ] || [ ! -e "$record" ] || return 0
  path=$(readlink -f "$sys") || return 0
  case "$name" in
    js*) joy=1 ;;
    *) for j in "$sys"/device/js*; do [ -e "$j" ] && joy=1; done ;;
  esac
  mkdir -p "$ROOT/run/udev/data" || return 0
  [ -e "$ROOT/run/udev/control" ] || : > "$ROOT/run/udev/control"
  {
    printf 'I:1\nE:ID_INPUT=1\n'
    if [ "$joy" = 1 ]; then printf 'E:ID_INPUT_JOYSTICK=1\n'; else printf 'E:ID_INPUT_KEY=1\nE:ID_INPUT_KEYBOARD=1\n'; fi
    printf 'E:DEVNAME=/dev/input/%s\nE:DEVPATH=%s\nE:SUBSYSTEM=input\nE:MAJOR=%s\nE:MINOR=%s\nV:1\n' \
      "$name" "${path#/sys}" "${dev%%:*}" "${dev#*:}"
  } > "$record.tmp" && mv -f "$record.tmp" "$record"
}
mustardos_input_tick() {
  local f n d now= m
  for f in /sys/class/input/event* /sys/class/input/js*; do
    [ -r "$f/dev" ] || continue
    read -r d < "$f/dev" || continue
    n=${f##*/}
    now="$now $n=$d"
    case " $MUSTARDOS_INPUTS " in *" $n=$d "*) continue ;; esac
    mustardos_input_add "$n" "$d" "$f" "$MUSTARDOS_INPUTS_SEEN"
  done
  for m in $MUSTARDOS_INPUTS; do
    case " $now " in *" $m "*) continue ;; esac
    n=${m%%=*}
    [ ! -c "$ROOT/dev/input/$n" ] || rm -f "$ROOT/dev/input/$n"
    rm -f "$ROOT/run/udev/data/c${m#*=}"
  done
  MUSTARDOS_INPUTS=${now# }
  MUSTARDOS_INPUTS_SEEN=1
}

# Fn+Start held for 2 s leaves for Android, as in the other systems. The guest
# supervisor's own watcher does not run under the port's init, and muinput
# holds the pad for itself; the helper reads the pad's live key state, which
# the grab does not hide. It ends with the session (the payload's PID).
mustardos_leave_watch() {
  [ "$("$KEYHELD" --has-leave-hold 2>/dev/null)" = leave-hold ] || return 0
  "$KEYHELD" --leave-hold 2000 "$1" 2>/dev/null || return 0
  [ -f "$ROOT/run/.a36-input-follow" ] || return 0
  log "MustardOS: Fn+Start held, back to Android"
  : > "$ROOT/run/.a36-session-exit"
}
