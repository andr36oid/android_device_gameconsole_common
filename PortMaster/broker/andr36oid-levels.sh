#!/system/bin/sh
# The fullscreen brokers share Android level conversion, not codec ownership.

levels_music_plan() {
  local spk hp force codec path value jack
  spk=20; hp=20; force=0
  for codec in /proc/device-tree/*/*/codec; do
    for path in spk hp; do
      [ -r "$codec/$path-volume" ] || continue
      value=$(od -An -tu1 "$codec/$path-volume" | awk 'NF==4 && $1+$2+$3==0 {print ($4<3 ? 3 : $4)}')
      case "$value" in ''|*[!0-9]*) continue ;; esac
      case "$path" in spk) spk=$value ;; hp) hp=$value ;; esac
    done
  done
  case "$(cat /sys/module/snd_soc_rk817/parameters/force_spk_hp 2>/dev/null)" in Y|1) force=1 ;; esac
  case "$(tr -d '\000' </proc/device-tree/model)" in
    'R36S clone Soy Sauce V04, Panel 2 (experimental)') force=1 ;;
  esac
  jack=$(/system/bin/andr36oid-guest --headphone-state 2>/dev/null) || jack=unknown
  dumpsys -t 4 audio | awk -v spk="$spk" -v hp="$hp" -v force="$force" \
      -v jack="$jack" -v output="$STATE/levels.music.route" '
    /^- STREAM_/ { music=($2=="STREAM_MUSIC:") }
    music && $1=="Max:" { max=$2 }
    music && /streamVolume:/ { sub(/.*streamVolume:[[:space:]]*/, ""); level=$0 }
    music && $1=="Devices:" { sub(/^[[:space:]]*Devices:[[:space:]]*/, ""); route=$0 }
    music && $1=="Muted:" { muted=$2 }
    music && /Muted Internally:/ { internal=$NF }
    /mSafeMediaVolumeIndex=/ { sub(/.*=/, ""); safe=$0 }
    /mSafeMediaVolumeState=/ { sub(/.*=/, ""); safe_state=$0 }
    END {
      if (max !~ /^[0-9]+$/ || level !~ /^[0-9]+$/ || level+0>max+0 || max+0<1) exit 1
      ceiling=max+0
      if (safe_state!="SAFE_MEDIA_VOLUME_DISABLED" && safe_state!="SAFE_MEDIA_VOLUME_INACTIVE") {
        if (safe !~ /^[0-9]+$/) exit 1
        ceiling=int(safe/10); if (ceiling>max) ceiling=max
      }
      # a muted stream says nothing about key presses on the way back
      if (route!="") print jack, (muted=="true" || internal=="true")?"-":level, max, route > output
      printf "%d %d %d %d %d %d\n", (muted=="true" || internal=="true")?0:level, max, ceiling, spk, hp, force
    }'
}

levels_reset() {
  rm -f "$STATE/levels.brightness.ready" "$STATE/levels.backlight" "$STATE/levels.brightness.return" "$STATE/levels.music.return" \
    "$STATE/levels.music.plan" "$STATE/levels.music.route" "$STATE/levels.music.seed" \
    "$STATE/levels.music.sent" "$STATE/levels.music.tmp" "$STATE/levels.sampled"
}

levels_snapshot_backlight() {
  local node maximum value
  for node in /sys/class/backlight/*/brightness; do
    [ -r "$node" ] || continue
    value=$(cat "$node") || return 1
    maximum=$(cat "${node%/brightness}/max_brightness") || return 1
    case "$value:$maximum" in *[!0-9:]*|:*|*:) return 1 ;; esac
    [ "$maximum" -ge 2 ] && [ "$maximum" -lt 65536 ] && [ "$value" -le "$maximum" ] || return 1
    node=$(readlink -f "$node") || return 1
    printf '%s %s %s\n' "$node" "$value" "$maximum" > "$STATE/levels.backlight"
    return $?
  done
  return 0
}

levels_screen_setting() {
  local raw=$1 maximum=$2 setting
  # The lights HAL truncates setting * 256 / (65536 / (max + 1)).
  setting=$(((raw * (65536 / (maximum + 1)) + 255) / 256))
  [ "$setting" -ge 4 ] || setting=4
  [ "$setting" -le 255 ] || setting=255
  printf '%s\n' "$setting"
}

# Only a fullscreen game-system launch creates this marker. Empty means
# startup has not shown a frame yet, including an interrupted launch.
levels_frontend_visible() {
  local baseline node entry maximum raw
  [ -f "$STATE/levels.brightness.ready" ] || return 0
  baseline=$("$GUEST" --bounded-exec 2 -- "$GUEST" --frame-baseline) || return 1
  "$GUEST" --bounded-exec 6 -- "$GUEST" --wait-guest-frame "$baseline" 5000 || return 1
  read -r node entry maximum < "$STATE/levels.backlight" || return 1
  case "$node" in /sys/devices/*/brightness) ;; *) return 1 ;; esac
  raw=$(cat "$node") || return 1
  case "$raw" in ''|*[!0-9]*) return 1 ;; esac
  [ "$raw" -gt 0 ] && [ "$raw" -le "$maximum" ] || return 1
  printf '%s\n' "$raw" > "$STATE/levels.brightness.ready"
}

levels_capture_brightness() {
  local node entry maximum raw setting ready
  [ -s "$STATE/levels.backlight" ] || return 0
  read -r node entry maximum < "$STATE/levels.backlight" || return 1
  case "$node" in /sys/devices/*/brightness) ;; *) return 1 ;; esac
  raw=$(cat "$node") || return 1
  case "$raw" in ''|*[!0-9]*) return 1 ;; esac
  # Zero can also mean the panel is blanked. Android's visible minimum is 4.
  [ "$raw" -gt 0 ] && [ "$raw" -ne "$entry" ] && [ "$raw" -le "$maximum" ] || return 0
  if [ -f "$STATE/levels.brightness.ready" ]; then
    # The frontend may have applied its saved level during startup.
    read -r ready < "$STATE/levels.brightness.ready" || return 0
    case "$ready" in ''|*[!0-9]*) return 0 ;; esac
    [ "$ready" -gt 0 ] && [ "$ready" -le "$maximum" ] && [ "$raw" -ne "$ready" ] || return 0
  fi
  setting=$(levels_screen_setting "$raw" "$maximum") || return 1
  raw=$((setting * 256 / (65536 / (maximum + 1))))
  [ "$raw" -le "$maximum" ] || raw=$maximum
  printf '%s %s %s\n' "$node" "$raw" "$setting" > "$STATE/levels.brightness.return"
}

levels_restore_backlight() {
  local node raw extra target
  [ -s "$STATE/levels.backlight" ] || return 0
  read -r node raw extra < "$STATE/levels.backlight" || return 1
  if [ -s "$STATE/levels.brightness.return" ]; then
    read -r target raw extra < "$STATE/levels.brightness.return" || return 1
    [ "$node" = "$target" ] || return 1
  fi
  case "$node" in /sys/devices/*/brightness) ;; *) return 1 ;; esac
  case "$raw" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$raw" > "$node"
}

levels_current_music() {
  timeout -k 1 4 dumpsys -t 3 audio | awk '
    /^- STREAM_/ { music=($2=="STREAM_MUSIC:") }
    music && /streamVolume:/ { sub(/.*streamVolume:[[:space:]]*/, ""); level=$0 }
    music && $1=="Devices:" { sub(/^[[:space:]]*Devices:[[:space:]]*/, ""); route=$0 }
    END { if (level ~ /^[0-9]+$/ && route!="") print level, route; else exit 1 }
  '
}

levels_apply() {
  local node raw screen
  if [ -s "$STATE/levels.brightness.return" ]; then
    read -r node raw screen < "$STATE/levels.brightness.return" || return 1
    case "$screen" in ''|*[!0-9]*) return 1 ;; esac
    timeout -k 1 4 settings --user current put system screen_brightness "$screen" || return 1
    log "levels: Android brightness=$screen (backlight=$raw)"
    rm -f "$STATE/levels.brightness.return"
  fi
  [ ! -s "$STATE/levels.music.return" ] || levels_apply_music
}

# The game system's level goes to Android, plus what the volume keys did meanwhile: Android
# comes back with its old level and the keys move that one.
levels_apply_music() {
  local music entry_jack entry target current audio before check max sent_before sent sent_route
  read -r music < "$STATE/levels.music.return" || return 1
  case "$music" in ''|*[!0-9]*) return 1 ;; esac
  entry=; target=; max=
  if [ -s "$STATE/levels.music.route" ]; then
    read -r entry_jack entry max target < "$STATE/levels.music.route" || return 1
    current=$(/system/bin/andr36oid-guest --headphone-state 2>/dev/null) || current=unknown
    # another output has a level of its own
    case "$entry_jack:$current" in 0:1|1:0) target=; entry= ;; esac
  fi
  # AudioService can come up on its default speaker before the jack route.
  # Wait for the output that was active on entry.
  audio=$(levels_current_music) || return 1
  before=${audio%% *}
  current=${audio#* }
  [ -z "$target" ] || [ "$current" = "$target" ] || return 1
  target=$current
  sent=
  if [ -s "$STATE/levels.music.sent" ]; then
    read -r sent_before sent sent_route < "$STATE/levels.music.sent" || return 1
    if [ "$sent_route" != "$target" ]; then sent=
    elif [ "$before" != "$sent_before" ] || [ "$sent" = "$before" ]; then
      levels_music_done "$before" "$target"; return
    fi
  fi
  if [ -z "$sent" ]; then
    sent=$music
    case "$entry" in ''|*[!0-9]*) ;; *) sent=$((music + before - entry)) ;; esac
    case "$max" in ''|*[!0-9]*) max=$music ;; esac
    [ "$sent" -le "$max" ] || sent=$max
    [ "$sent" -ge 0 ] || sent=0
    printf '%s %s %s\n' "$before" "$sent" "$target" > "$STATE/levels.music.sent" || return 1
  fi
  timeout -k 1 4 cmd media_session volume --stream 3 --set "$sent" || return 1
  # Only its old level coming back means it did not take. Any other is the keys' doing.
  for check in first second; do
    sleep 0.35
    audio=$(levels_current_music) || return 1
    current=${audio%% *}
    [ "${audio#* }" = "$target" ] || return 1
    [ "$current" != "$before" ] || [ "$sent" = "$before" ] || return 1
  done
  levels_music_done "$current" "$target"
}

levels_music_done() {
  log "levels: Android music index=$1 route=$2"
  rm -f "$STATE/levels.music.return" "$STATE/levels.music.route" "$STATE/levels.music.sent"
}

levels_wait_apply() {
  local now deadline
  [ -s "$STATE/levels.brightness.return" ] || [ -s "$STATE/levels.music.return" ] || return 0
  now=$(cut -d. -f1 /proc/uptime)
  deadline=$((now + $1))
  while [ "$now" -lt "$deadline" ]; do
    if [ "$(getprop service.bootanim.exit)" = 1 ] &&
       timeout -k 1 2 service check settings | grep -qx 'Service settings: found' &&
       timeout -k 1 2 service check audio | grep -qx 'Service audio: found'; then
      levels_apply && return 0
    fi
    sleep 1
    now=$(cut -d. -f1 /proc/uptime)
  done
  return 1
}
