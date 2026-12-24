#!/system/bin/sh
# Guest integration overrides. The original compatibility rewrites are retained
# only for audit history; the native input ABI uses a fresh, separate overlay.
GUEST=${A36_GUEST:-/system/bin/andr36oid-guest}
FN_WATCH=${A36_FN_WATCH:-/system/bin/andr36oid-fn-watch}
mount_rootfs() {
  if [ -n "$IMAGE" ]; then
    mount_generic_rootfs || return 1
    FAMILY=${IMAGE_ID:-generic}; GENERATION=generic
    return 0
  fi
  mount_managed_rootfs
}
scan_images() {
  scan_managed_images || return 1
  update_settings_entry org.andr36oid.subsystemsetup
}
publish_setup_complete() {
  [ -n "$IMAGE" ] && return 0
  local version helper
  helper=${DIRECT_HELPER:-/system/bin/andr36oid-direct}
  version=$(cat "$ROOT/home/ark/.config/.VERSION" "$ROOT/etc/os-release" 2>/dev/null | head -12 | tr -d '\r')
  if [ -x "$helper" ]; then
    printf '%s\n' "$version" | "$helper" setup-publish "$STATE" "$CONTROL" "$FAMILY" "$GENERATION" "$EFFECTIVE" || return 1
  else
  mkdir -p "$CONTROL/ready" "$CONTROL/versions"
  printf '%s\n' "$EFFECTIVE" > "$CONTROL/ready/$(ready_key).tmp" || return 1
  "$SUPPORT" fsync "$CONTROL/ready/$(ready_key).tmp" || return 1
  mv "$CONTROL/ready/$(ready_key).tmp" "$CONTROL/ready/$(ready_key)" || return 1
  "$SUPPORT" fsync "$CONTROL/ready" || return 1
  printf '%s\n' "$version" > "$CONTROL/versions/$(ready_key)"
  "$SUPPORT" fsync "$CONTROL/versions/$(ready_key)" || return 1
  cp "$CONTROL/versions/$(ready_key)" "$STATE/version.txt"; chmod 0644 "$STATE/version.txt"
  fi
  publish ready 1
  [ "$(getprop persist.andr36oid.subsystem.booted)" = 1 ] || setprop persist.andr36oid.subsystem.booted 1
  # Readiness is already published. A delayed Settings Binder response must
  # not block guest staging. Android also refreshes this row on framework boot.
  if [ "${A36_DIRECT_BOOT:-0}" != 1 ]; then
    update_settings_entry org.andr36oid.subsystemsetup </dev/null >/dev/null 2>&1 6<&- 7>&- 8>&- 9>&- &
  fi
  # Join the native setup worker, never wait on its queue while holding the
  # broker operation lock. The firstboot gate revalidates durable readiness.
  # Direct admission already requires the first-boot certificate. A completed
  # Android boot also needs no repeat BOOT mount/certificate worker per launch.
  if [ "${A36_DIRECT_BOOT:-0}" != 1 ] && [ "$(getprop sys.andr36oid.firstboot.done)" != 1 ] && command -v gameconsole-setup >/dev/null; then
    gameconsole-setup firstboot >/dev/null 2>&1 7>&- 9>&- &
  fi
}
select_image() {
  local selected
  selected=$(prop select_id)
  valid_id "$selected" || return 2
  acquire_waiting select || return 1
  trap 'release_operation' EXIT
  resolve_selected_image "$selected" || return 1
  # Choosing the default never discards either container's writable state.
  setprop "$SELECT_PROP" "$selected" || return 1
  publish select_error ""
  operation_done "done"
  release_operation; trap - EXIT
  # The choice is made, whatever the scan does. A start asked for meanwhile goes first; its
  # return scans again.
  scan_images || :
  if command -v gameconsole-setup >/dev/null; then gameconsole-setup reconcile-ports >/dev/null 2>&1 7>&- 9>&- & fi
}

# Native buttonmon historically uses alias existence to select event2. Append
# an override after its function definitions: queries expand event_num at call
# time. Resolve the actual alias, including multi-digit event numbers.
repair_native_buttonmon() {
  local helper staging codes
  helper=$(root_path "$ROOT" /usr/local/bin/buttonmon.sh) || return 1
  [ -f "$helper" ] || return 0
  codes=$(root_path "$ROOT" /usr/local/libexec/andr36oid-pad-codes) || return 1
  mkdir -p "${codes%/*}" || return 1
  if ! cmp -s /system/bin/andr36oid-pad-codes "$codes"; then
    cp /system/bin/andr36oid-pad-codes "$codes.tmp" && chmod 0755 "$codes.tmp" &&
      mv -f "$codes.tmp" "$codes" || { rm -f "$codes.tmp"; return 1; }
  fi
  grep -q '^# andr36oid native pad alias v2$' "$helper" && return 0
  staging=$(mktemp "${helper%/*}/.a36-buttonmon.XXXXXX") || return 1
  cp -p "$helper" "$staging" || { rm -f "$staging"; return 1; }
  cat >> "$staging" <<'A36_BUTTONMON'

# andr36oid native pad alias v2
a36_pad_alias=/dev/input/by-path/platform-odroidgo3-joypad-event-joystick
if [ -e "$a36_pad_alias" ]; then
  a36_pad_node=$(readlink -f "$a36_pad_alias") || return 1
  case "$a36_pad_node" in /dev/input/event*) ;; *) return 1 ;; esac
  a36_pad_number=${a36_pad_node#/dev/input/event}
  case "$a36_pad_number" in ''|*[!0-9]*) return 1 ;; esac
  event_num=$a36_pad_number
  a36_pad_codes=$(/usr/local/libexec/andr36oid-pad-codes "$a36_pad_node") || return 1
  read -r event_btn_a event_btn_b event_btn_x event_btn_y event_btn_r1 event_btn_r2 \
    event_btn_l1 event_btn_l2 event_btn_hk <<< "$a36_pad_codes"
fi
unset a36_pad_alias a36_pad_node a36_pad_number a36_pad_codes
A36_BUTTONMON
  mv -f "$staging" "$helper" || { rm -f "$staging"; return 1; }
}
repair_native_fn_watcher() {
  local helper staging
  helper=$(root_path "$ROOT" /usr/local/bin/fn_menu_watcher.sh) || return 1
  [ -f "$helper" ] || return 0
  # Replace the image helper at its original path so both the wrapper and
  # fn-menu-watcher.service use the same state machine, with just one sender.
  [ -x "$FN_WATCH" ] || return 1
  cmp -s "$FN_WATCH" "$helper" && return 0
  staging=$(mktemp "${helper%/*}/.a36-fn-watch.XXXXXX") || return 1
  cp "$FN_WATCH" "$staging" && chmod 0755 "$staging" && mv -f "$staging" "$helper" ||
    { rm -f "$staging"; return 1; }
}
# The image ships unterminated A/B quotes in both the live dingux profile and
# its restore copy. Repair the text syntax without changing the chosen layout.
repair_native_dingux_quotes() {
  local cfg staging
  for cfg in /opt/dingux/oshgamepad.cfg /opt/dingux/oshgamepad.cfg.bak; do
    cfg=$(root_path "$ROOT" "$cfg") || return 1
    [ -f "$cfg" ] || continue
    staging=$(mktemp "${cfg%/*}/.a36-dingux.XXXXXX") || return 1
    cp -p "$cfg" "$staging" || { rm -f "$staging"; return 1; }
    if ! awk '
      {
        key=$0; sub(/[[:space:]]*=.*$/, "", key); sub(/^[[:space:]]*/, "", key)
        if (key ~ /^input_(player1_)?[ab]_btn$/ && index($0, "=")) {
          value=substr($0, index($0, "=")+1)
          if (value ~ /^[[:space:]]*"?[0-9]+"?[[:space:]]*$/) {
            gsub(/["[:space:]]/, "", value)
            $0=key " = \"" value "\""
          }
        }
        print
      }
    ' "$cfg" > "$staging"; then rm -f "$staging"; return 1; fi
    if cmp -s "$cfg" "$staging"; then rm -f "$staging"
    else mv -f "$staging" "$cfg" || { rm -f "$staging"; return 1; }; fi
  done
}
prime_native_input() {
  # Upstream contains two competing GO profiles, one with invalid axes/button A.
  # Correct that default defect AFTER supplying its native kernel ABI. No emulator-
  # wide numeric rewrites, launch-script patches or SDL override environment.
  [ -z "$IMAGE" ] || return 0
  repair_native_buttonmon || return 1
  repair_native_fn_watcher || return 1
  # dingux is one launcher among many; a quote-repair I/O error must not block the
  # whole handoff (same rule as the gamma snapshot).
  repair_native_dingux_quotes || log "dingux gamepad quote repair skipped; continuing"
  local dir cfg
  for dir in "$ROOT/home/ark/.config/retroarch/autoconfig/udev" "$ROOT/home/ark/.config/retroarch32/autoconfig/udev"; do
    dir=$(root_path "$ROOT" "${dir#"$ROOT"}") || return 1
    [ -d "$dir" ] || continue
    [ ! -f "$dir/.andr36oid-native1" ] || continue
    for cfg in "$dir/GO-Super Gamepad.cfg" "$dir/go_super_gamepad.cfg"; do
      cfg=$(root_path "$ROOT" "${cfg#"$ROOT"}") || return 1
      cat > "$cfg" <<'EOF'
input_driver = "udev"
input_device = "GO-Super Gamepad"
input_vendor_id = "18507"
input_product_id = "4352"
input_b_btn = "0"
input_a_btn = "1"
input_x_btn = "2"
input_y_btn = "3"
input_l_btn = "4"
input_r_btn = "5"
input_l2_btn = "6"
input_r2_btn = "7"
input_up_btn = "8"
input_down_btn = "9"
input_left_btn = "10"
input_right_btn = "11"
input_select_btn = "12"
input_start_btn = "13"
input_l3_btn = "14"
input_r3_btn = "15"
input_enable_hotkey_btn = "12"
input_menu_toggle_btn = "16"
input_l_x_plus_axis = "+0"
input_l_x_minus_axis = "-0"
input_l_y_plus_axis = "+1"
input_l_y_minus_axis = "-1"
input_r_x_plus_axis = "+2"
input_r_x_minus_axis = "-2"
input_r_y_plus_axis = "+3"
input_r_y_minus_axis = "-3"
EOF
    done
    : > "$dir/.andr36oid-native1"
  done
  # Kodi's Linux peripheral map is identified by exact button/axis counts.
  dir="$ROOT/home/ark/.kodi/userdata/addon_data/peripheral.joystick/resources/buttonmaps/xml/linux"
  dir=$(root_path "$ROOT" "${dir#"$ROOT"}") || return 1
  mkdir -p "$dir"
  if [ ! -e "$dir/GO-Super_Gamepad_17b_4a.xml" ]; then
    cat > "$dir/GO-Super_Gamepad_17b_4a.xml" <<'EOF'
<buttonmap><device name="GO-Super Gamepad" provider="linux" buttoncount="17" axiscount="4">
<controller id="game.controller.default">
<feature name="a" button="0"/><feature name="b" button="1"/>
<feature name="x" button="2"/><feature name="y" button="3"/>
<feature name="leftbumper" button="4"/><feature name="rightbumper" button="5"/>
<feature name="lefttrigger" button="6"/><feature name="righttrigger" button="7"/>
<feature name="up" button="8"/><feature name="down" button="9"/>
<feature name="left" button="10"/><feature name="right" button="11"/>
<feature name="back" button="12"/><feature name="start" button="13"/>
<feature name="leftthumb" button="14"/><feature name="rightthumb" button="15"/>
<feature name="guide" button="16"/>
<feature name="leftstick"><up axis="-1"/><down axis="+1"/><left axis="-0"/><right axis="+0"/></feature>
<feature name="rightstick"><up axis="-3"/><down axis="+3"/><left axis="-2"/><right axis="+2"/></feature>
</controller></device></buttonmap>
EOF
    # written as dArkOSen ships it (B confirms); A where its switch is set to A
    [ -e "$(root_path "$ROOT" /var/cache/Switch_AB)" ] || confirm_edit "${dir#"$ROOT"}/GO-Super_Gamepad_17b_4a.xml" \
      -e 's/feature name="a" button="0"/feature name="a" button="1"/' -e 's/feature name="b" button="1"/feature name="b" button="0"/'
  fi
  guest_pad_known || log "controller file not copied; continuing"
  apply_confirm_button || log "confirm button switch skipped; continuing"
}
# dArkOS4Clone and ArkOS4Clone keep the menu's file for this pad in ~/.quirks and put it in place
# with their own boot script, which does not run here: EmulationStation did not know the pad and
# asked to set up the buttons at the first start (clone #25). A mapping for this pad stays. It is
# found by the pad's name, as EmulationStation does: SDL 2.26 and newer put a checksum in the GUID.
# One without any stick, from that setup in an older release, is replaced once. Other pads the
# player set up in the same file stay.
guest_pad_known() {
  local from file mark others='' pad='deviceName="GO-Super Gamepad"'
  from=$(root_path "$ROOT" /home/ark/.quirks/es_input.cfg) || return 1
  [ -f "$from" ] && grep -q "$pad" "$from" || return 0
  file=$(root_path "$ROOT" /etc/emulationstation/es_input.cfg) || return 1
  mark=$(root_path "$ROOT" /var/cache/andr36oid-pad-known) || return 1
  [ -d "${file%/*}" ] || return 0
  if grep -qs "$pad" "$file"; then
    [ ! -e "$mark" ] && ! pad_blocks 1 "$file" | grep -q 'type="axis"' || return 0
  fi
  [ ! -s "$file" ] || others=$(pad_blocks 0 "$file") || return 1
  if [ -n "$others" ]; then
    { sed 's/<\/inputList>.*//' "$from" && printf '%s\n</inputList>\n' "$others"; } > "$file.andr36oid-tmp" &&
      cat "$file.andr36oid-tmp" > "$file" || { rm -f "$file.andr36oid-tmp"; return 1; }
    rm -f "$file.andr36oid-tmp"
  else
    cat "$from" > "$file" || return 1
  fi
  chmod 0644 "$file"
  : > "$mark" || return 1
  log "controller: this system's own file for the pad is in place"
}
# The controllers in an es_input.cfg: $1 1 the console's own pad, 0 all others.
pad_blocks() {
  awk -v own="$1" '{s = s $0 "\n"} END {
    while ((i = index(s, "<inputConfig ")) > 0) {
      s = substr(s, i); i = index(s, ">")
      if (substr(s, i - 1, 1) != "/") {if (!(i = index(s, "</inputConfig>"))) exit; i += 13}
      if ((index(substr(s, 1, i), "deviceName=\"GO-Super Gamepad\"") > 0) == own) print "\t" substr(s, 1, i)
      s = substr(s, i + 1)
    }}' "$2"
}
# The confirm button (owner 2026-12-02). dArkOSen ships B to confirm and A to go back
# (its "US" buttons: /var/cache/Switch_AB, EmulationStation's InvertButtons). The subsystem
# setting "Confirm with A" (persist.andr36oid.subsystem.confirm_a, default 1) makes A confirm,
# as in Android. The edits are those of dArkOSen's own "SWITCH A/B BUTTONS GLOBALLY"
# (usr/local/bin/b_swap.sh), made from here before the session. Only a changed setting
# switches, so a switch made in EmulationStation's menu stays until the setting changes.
apply_confirm_button() {
  local want flag mark have
  want=$(getprop persist.andr36oid.subsystem.confirm_a 2>/dev/null); [ "$want" = 0 ] || want=1
  have=$(root_path "$ROOT" /usr/local/bin/b_swap.sh) || return 1
  [ -e "$have" ] || return 0
  flag=$(root_path "$ROOT" /var/cache/Switch_AB) || return 1
  mark=$(root_path "$ROOT" /var/cache/andr36oid-confirm-a) || return 1
  [ "$(cat "$mark" 2>/dev/null)" != "$want" ] || return 0
  have=1; [ ! -e "$flag" ] || have=0
  if [ "$have" != "$want" ]; then
    switch_confirm_button "$want" "$flag" || return 1
  fi
  printf '%s\n' "$want" > "$mark" || return 1
  log "confirm button: $([ "$want" = 1 ] && echo A || echo B)"
}
# One guest file through sed, written back into the same file so its owner and mode stay
# (EmulationStation runs as ark and saves its settings there). A missing file is skipped.
confirm_edit() {
  local file="$1" tmp; shift
  file=$(root_path "$ROOT" "$file") || return 1
  [ -f "$file" ] || return 0
  tmp=$file.andr36oid-tmp
  sed "$@" "$file" > "$tmp" && cat "$tmp" > "$file"; local rc=$?
  rm -f "$tmp"; return $rc
}
# $1 1: A confirms ("JP"), 0: B confirms ("US"); $2 the Switch_AB flag.
switch_confirm_button() {
  local a=1 b=0 key_a=enter key_b=esc swap=false es
  [ "$1" = 1 ] || { a=0; b=1; key_a=esc; key_b=enter; swap=true; }
  confirm_edit /opt/inttools/keys.gptk -e "s/^a = .*/a = $key_a/" -e "s/^b = .*/b = $key_b/" || return 1
  confirm_edit /opt/dingux/oshgamepad.cfg -e "s|^input_player1_a_btn = .*|input_player1_a_btn = \"$a\"|" \
    -e "s|^input_player1_b_btn = .*|input_player1_b_btn = \"$b\"|" || return 1
  confirm_edit /opt/system/Tools/PortMaster/gamecontrollerdb.txt \
    -e "/^190000004b4800000011000000010000,/s/a:b[01],b:b[01]/a:b$a,b:b$b/" || return 1
  confirm_edit /home/ark/.config/retroarch/retroarch.cfg \
    -e "s/^menu_swap_ok_cancel_buttons = .*/menu_swap_ok_cancel_buttons = \"$swap\"/" || return 1
  confirm_edit /home/ark/.config/retroarch32/retroarch.cfg \
    -e "s/^menu_swap_ok_cancel_buttons = .*/menu_swap_ok_cancel_buttons = \"$swap\"/" || return 1
  confirm_edit /opt/system/Tools/ThemeMaster/paramcontrols.txt \
    -e "s/a_key = 30[45]/a_key = 30$((4+a))/" -e "s/b_key = 30[45]/b_key = 30$((4+b))/" || return 1
  confirm_edit /opt/351Files/351Files.cfg -e "s/^OK=[01]\$/OK=$a/" -e "s/^BACK=[01]\$/BACK=$b/" || return 1
  confirm_edit /home/ark/.kodi/userdata/addon_data/peripheral.joystick/resources/buttonmaps/xml/linux/GO-Super_Gamepad_17b_4a.xml \
    -e "s/feature name=\"a\" button=\"[01]\"/feature name=\"a\" button=\"$a\"/" \
    -e "s/feature name=\"b\" button=\"[01]\"/feature name=\"b\" button=\"$b\"/" || return 1
  # EmulationStation: InvertButtons only for B, one line, after the first as dArkOSen does
  confirm_edit /home/ark/.emulationstation/es_settings.cfg -e '/bool name="InvertButtons"/d' || return 1
  if [ "$1" = 0 ]; then
    es=$(root_path "$ROOT" /home/ark/.emulationstation/es_settings.cfg) || return 1
    if [ -f "$es" ]; then
      { IFS= read -r line; printf '%s\n%s\n' "$line" '<bool name="InvertButtons" value="true" />'; cat; } \
        < "$es" > "$es.andr36oid-tmp" && cat "$es.andr36oid-tmp" > "$es"; local rc=$?
      rm -f "$es.andr36oid-tmp"; [ "$rc" = 0 ] || return 1
    fi
    : > "$2" || return 1
  else
    rm -f "$2" || return 1
  fi
}
# Hotkey daemons start inside the same PID namespace as the frontend.
start_hotkeys() { :; }
# EmulationStation's systems file. ES and every tool read and write the same real
# file, so an edit (sed -i renames a new file over it) works, is read at the
# next ES start and stays in the image. Nothing is mounted over it: a rename onto
# a mount point fails. During an ES session that file carries our launch commands,
# which need helpers in /run; before it we save the native file next to it as
# .andr36oid-es-base, and after it (or at the next start, after a power cut) each
# of our commands is replaced by its native one and everything else is kept.
ES_PORTS_COMMAND='sudo perfmax %GOVERNOR% %ROM%; nice -n -19 %ROM%; sudo perfnorm'
# Ours. A power cut can leave it in the image, and an older release does not know
# it: without the helper in /run it runs the native command.
ES_PORTS_LAUNCH="if [ -x /run/andr36oid-port-launch ]; then /run/andr36oid-port-launch %ROM% %GOVERNOR%; else $ES_PORTS_COMMAND; fi"
es_config_ours() { grep -Eq '<command>(if \[ -x )?/run/andr36oid-' "$1"; }
# ES needs the closing tag; a file without it was cut short.
es_config_whole() { [ -s "$1" ] && grep -q '</systemList>' "$1"; }
# Print file $1 with native commands. $2 is the saved native file; without it
# the image's own file is used.
es_config_native() {
  local ref=$2
  if ! es_config_ours "$1"; then cat "$1"; return; fi
  [ -f "$ref" ] || ref="${LOWER:-}/etc/emulationstation/es_systems.cfg"
  [ -f "$ref" ] || ref=/dev/null
  awk -v ports="$ES_PORTS_COMMAND" '
    function ours(t) { return index(t,run)==1 || index(t,"if [ -x " run)==1 }
    function inner(b, tag,   s, e) {
      s=index(b,"<" tag ">"); if(!s) return 0
      s+=length(tag)+2
      e=index(substr(b,s),"</" tag ">"); if(!e) return 0
      at=s; text=substr(b,s,e-1); return 1
    }
    function put(b, value) { return substr(b,1,at-1) value substr(b,at+length(text)) }
    function flush_block(b,   name) {
      if(pass==1) {
        if(!inner(b,"name")) return
        name=text
        if((name in command) || !inner(b,"command") || ours(text)) return
        command[name]=text
        if(inner(b,"path") && text ~ /\/$/) slash[name]=1
        return
      }
      if(inner(b,"command") && ours(text)) {
        name="ports"
        if(index(text,wrapper)==1) {
          name=substr(text,length(wrapper)+1)
          name=substr(name,1,index(name," %ROM%")-1)
        }
        if(name in command) {
          b=put(b,command[name])
          # The content helper also drops the slash at the end of the path.
          if((name in slash) && inner(b,"path") && text !~ /\/$/) b=put(b,text "/")
        } else if(name=="ports") b=put(b,ports)
      }
      printf "%s",b
    }
    BEGIN { run="/run/andr36oid-"; wrapper=run "content-helper content-es " }
    FNR==1 { inside=0; comment=0; block="" }
    {
      # A system that is commented out must not supply the native command.
      start=index($0,"<system>"); note=index($0,"<!--")
      if(start && note && note<start && !index(substr($0,note,start-note),"-->")) comment=1
      if(!inside && start && (pass==2 || !comment)) { inside=1; block="" }
      if(inside) {
        block=block $0 "\n"
        if(index($0,"</system>")) { inside=0; flush_block(block); block="" }
        next
      }
      if(index($0,"<!--")) comment=1
      if(index($0,"-->")) comment=0
      if(pass==2) print
    }
    END { if(inside && pass==2) printf "%s",block }
  ' pass=1 "$ref" pass=2 "$1"
}
# Replace $2 with the contents of $1. The new file is complete on storage
# before it gets the name: ES cannot start with an empty systems file.
es_config_install() {
  local temporary="${2%/*}/.andr36oid-es-new"
  if cp -p "$ES_CFG" "$temporary" && cat "$1" > "$temporary" &&
     "$SUPPORT" fsync "$temporary" && mv -f "$temporary" "$2"; then return 0; fi 2>/dev/null
  rm -f "$temporary"
  return 1
}
es_config_find() {
  ES_CFG=$(root_path "$ROOT" /etc/emulationstation/es_systems.cfg) || return 1
  ES_BASE="${ES_CFG%/*}/.andr36oid-es-base"
  ES_VIEW="$ROOT/run/andr36oid-es-systems.cfg"
  es_config_whole "$ES_CFG" || es_config_heal
}
# A tool that writes without fsync and a power cut leave an empty or short file.
# ES would not start any more, so put our saved copy or the image's own back.
es_config_heal() {
  local good temporary="${ES_CFG%/*}/.andr36oid-es-new"
  for good in "$ES_BASE" "${LOWER:-}/etc/emulationstation/es_systems.cfg"; do
    es_config_whole "$good" || continue
    # Perhaps somebody's own edit with a mistake: keep it for them to look at.
    [ ! -s "$ES_CFG" ] || cp -p "$ES_CFG" "$ES_CFG.damaged" 2>/dev/null
    if { cp -p "$good" "$temporary" && "$SUPPORT" fsync "$temporary" && mv -f "$temporary" "$ES_CFG"; } 2>/dev/null; then
      log 'ES systems file: was damaged, put back the last good one'
      return 0
    fi
    rm -f "$temporary"
    log 'ES systems file: damaged, and the good copy could not be written'
    return 1
  done
  return 1
}
# Put the native file back, with the edits of the session.
es_config_restore() {
  local native="$ROOT/run/andr36oid-es-systems.native"
  # A card switch that was cut off is replayed at the next start; it needs the saved file.
  [ ! -e "${ES_CFG%/*}/.andr36oid-es-change" ] || return 0
  if [ -f "$ES_BASE" ] && [ -f "$ES_VIEW" ] && cmp -s "$ES_VIEW" "$ES_CFG"; then
    mv -f "$ES_BASE" "$ES_CFG" || return 1
  elif es_config_ours "$ES_CFG"; then
    es_config_native "$ES_CFG" "$ES_BASE" > "$native" && es_config_install "$native" "$ES_CFG" || return 1
  fi
  rm -f "$ES_BASE" "$ES_VIEW" "$native"
}
# After the session (settle_session_gamelists runs this beside the network reset).
finish_es_config() {
  [ -z "${IMAGE:-}" ] && es_config_find || return 0
  es_config_restore || log 'ES systems file: native commands not restored yet; the next start does it'
}
# Before every ES start by the broker, and when DavOS restarts its own ES.
prepare_es_config() {
  [ -z "$IMAGE" ] || return 0
  es_config_find || return 0
  if [ "${cmd:-start}" != start ]; then
    # A port, tool or RetroArch start has no ES: leave the native file to it.
    rm -f "$ES_VIEW"
    es_config_restore || log 'ES systems file: native commands not restored'
    return 0
  fi
  repair_port_launch_boundary || return 1
  [ -f "$ES_VIEW" ] || return 0
  # The helper parses strictly. An edit it cannot read must not lock the system
  # out: the ports command is in place already, the scanner menus stay native.
  if [ -n "${CONTAINER_CONTENT:-}" ]; then
    "$DIRECT_HELPER" content-configure "$ROOT" "$CONTAINER_CONTENT" || log 'ES systems file: private menus not set up (unreadable file?)'
  fi
  cmp -s "$ES_VIEW" "$ES_CFG" || es_config_install "$ES_VIEW" "$ES_CFG" ||
    log 'ES systems file: could not write our launch commands; ports start the native way'
}
# Our ES command wrapper gives immediate relaunch a synchronous stale-mount
# check, even when the previous launcher was SIGKILLed or replaced its EXIT
# trap. Writes the view for ES to /run; prepare_es_config installs it.
repair_port_launch_boundary() {
  local native="$ROOT/run/andr36oid-es-systems.native"
  rm -f "$ES_VIEW"
  es_config_native "$ES_CFG" "$ES_BASE" > "$native" || return 1
  if ! grep -Fq "<command>$ES_PORTS_COMMAND</command>" "$native"; then
    # Not a file we know: its own commands stay, also over ours from before.
    es_config_restore || log 'ES systems file: native commands not restored'
    return 0
  fi
  # First the helpers: after a power cut the file may carry our command already.
  # An ES restart inside DavOS may find the helper in use; it is the same file.
  cmp -s "$GUEST" "$ROOT/run/andr36oid-port-helper" ||
    cp "$GUEST" "$ROOT/run/andr36oid-port-helper" || return 1
  chmod 0755 "$ROOT/run/andr36oid-port-helper" || return 1
  cat > "$ROOT/run/andr36oid-port-launch" <<'PORT'
#!/bin/sh
attempt=0
until /run/andr36oid-port-helper --clean-port-mounts /; do
  attempt=$((attempt+1))
  if [ "$attempt" -ge 25 ]; then
    echo "Port runtime cleanup is still busy; refusing an overlapping launch"
    exit 125
  fi
  sleep 0.2
done
sudo perfmax "${2:-performance}" "$1"
nice -n -19 "$1"
status=$?
sudo perfnorm
exit "$status"
PORT
  chmod 0755 "$ROOT/run/andr36oid-port-launch" || return 1
  # The native file must be safe before ours takes its name.
  if cmp -s "$native" "$ES_CFG"; then
    { rm -f "$ES_BASE" && ln "$ES_CFG" "$ES_BASE"; } 2>/dev/null
  else
    cmp -s "$native" "$ES_BASE" || es_config_install "$native" "$ES_BASE"
  fi || { log 'ES systems file: no saved copy possible; ports start the native way'; return 0; }
  awk -v old="$ES_PORTS_COMMAND" -v new="$ES_PORTS_LAUNCH" '
    /<system>/ {ports=0}
    /<name>ports<\/name>/ {ports=1}
    ports && index($0,"<command>" old "</command>") {
      sub(/<command>.*<\/command>/,"<command>" new "</command>")
    }
    {print}
  ' "$native" > "$ES_VIEW.tmp" && mv -f "$ES_VIEW.tmp" "$ES_VIEW" || return 1
  log "ports: session-local prelaunch cleanup enabled"
}
# Keep native menu scripts and their user-visible behavior. Replace only the
# physical-storage transport and the ES sed, which the helper does durably.
# This is optional: native script changes or a read-only overlay must never
# prevent a session. Disable the whole adaptation on failure, so no adapted
# script is left depending on a partially installed service.
disable_storage_tools() {
  local path target original temporary
  STORAGE_TOOLS_READY=0
  log "storage tools disabled: $1; continuing with native tools"
  rm -f "$ROOT/run/andr36oid-storage-helper" 2>/dev/null || :
  for path in '/opt/system/System/USB Drive Mount.sh' '/opt/system/System/USB Drive Unmount.sh' \
      '/usr/local/bin/Switch to SD2 for Roms.sh' '/usr/local/bin/Switch to Main SD for Roms.sh'; do
    target=$(root_path "$ROOT" "$path") || continue
    original="$target.andr36oid-native"; temporary="$target.a36-storage.tmp"
    # A new native script may have replaced our overlay. Never replace it with
    # an older saved version. Only roll back files carrying our own marker.
    if [ -f "$original" ] && grep -q '^# andr36oid-storage-tools-v1$' "$target" 2>/dev/null; then
      { cp -p "$original" "$temporary" && mv -f "$temporary" "$target"; } 2>/dev/null || :
    fi
    rm -f "$temporary" "$original.tmp" 2>/dev/null || :
  done
  return 0
}
prepare_storage_tools() {
  STORAGE_TOOLS_READY=0
  STORAGE_TOOLS_ERROR='preparation failed'
  if prepare_storage_tools_apply 2>/dev/null; then
    return 0
  fi
  disable_storage_tools "$STORAGE_TOOLS_ERROR"
  return 0
}
prepare_storage_tools_apply() {
  local mode path target output original temporary found=0
  STORAGE_TOOLS_ERROR='config recovery failed'
  "$GUEST" --storage-recover "$ROOT" || return 1
  for mode in usb-mount usb-unmount sd2 main; do
    case "$mode" in
      usb-mount) path='/opt/system/System/USB Drive Mount.sh' ;;
      usb-unmount) path='/opt/system/System/USB Drive Unmount.sh' ;;
      sd2) path='/usr/local/bin/Switch to SD2 for Roms.sh' ;;
      main) path='/usr/local/bin/Switch to Main SD for Roms.sh' ;;
    esac
    STORAGE_TOOLS_ERROR="$path: overlay preparation failed"
    target=$(root_path "$ROOT" "$path") || return 1
    [ -f "$target" ] || continue
    found=1
    original="$target.andr36oid-native"; temporary="$target.a36-storage.tmp"
    if ! grep -q '^# andr36oid-storage-tools-v1$' "$target" || [ ! -f "$original" ]; then
      cp -p "$target" "$original.tmp" && mv -f "$original.tmp" "$original" || return 1
    fi
    mkdir -p "$ROOT/run/andr36oid-storage-tools" || return 1
    output="$ROOT/run/andr36oid-storage-tools/$mode"
    awk -v mode="$mode" '
      NR==1 {print; print "# andr36oid-storage-tools-v1"; next}
      /filesystem=.*lsblk -no FSTYPE \/dev\/(sda1|mmcblk1p1|mmcblk0p3)/ {
        if (mode=="usb-mount" || mode=="sd2" || mode=="main") {
          verb=(mode=="sd2"?"mount-sd2":mode=="main"?"mount-main":"mount-usb")
          print "filesystem=$(/run/andr36oid-storage-helper --storage " verb ")"
          print "status=$?"; transport++; next
        }
      }
      mode=="usb-mount" && /^sudo mount -t .*\/dev\/sda1 / { skipstatus=1; next }
      mode=="usb-mount" && skipstatus && /^status=\$\?/ {next}
      mode=="usb-unmount" && /^sudo umount \/mnt\/usbdrive/ {
        print "/run/andr36oid-storage-helper --storage unmount-usb"; transport++; next
      }
      (mode=="sd2" || mode=="main") && /^sudo umount -l \/opt\/system\/Tools/ {next}
      mode=="main" && /^sudo umount \/roms / {next}
      mode=="main" && /^sudo mount -t .*\/dev\/mmcblk0p3 / {next}
      mode=="main" && /^status=\$\?/ {next}
      mode=="sd2" && !skipped && /^if \[ "\$filesystem" = "ext4" \]; then/ {skipmount=1; skipped=1}
      mode=="sd2" && skipmount {if ($0 ~ /^status=\$\?/) skipmount=0; next}
      (mode=="sd2" && /^if test \$status -eq 0/) || (mode=="main" && /^if \[ \$status -eq 0 \]/) { success=1 }
      mode=="sd2" && success && /^then$/ {print; print "  sudo umount -l /opt/system/Tools";success=0;next}
      mode=="main" && success {print; print "  sudo umount -l /opt/system/Tools";success=0;next}
      (mode=="sd2" || mode=="main") && /sed -i .*<path>.*\/etc\/emulationstation\/es_systems.cfg/ {
        print "  /run/andr36oid-storage-helper --storage config-" (mode=="sd2"?"sd2":"main")
        config++; next
      }
      {print}
      END {
        if (mode=="main") {if(config!=1 || transport!=1)exit 1}
        else if(transport!=1 || (mode=="sd2" && (!skipped || config!=1)))exit 1
      }
    ' "$original" > "$output" || { STORAGE_TOOLS_ERROR="$path: unknown native script format"; return 1; }
    chmod 0755 "$output" || return 1
    if ! cmp -s "$output" "$target"; then
      cp -p "$target" "$temporary" && cat "$output" > "$temporary" &&
        mv -f "$temporary" "$target" || return 1
    fi
  done
  [ "$found" = 1 ] || return 0
  STORAGE_TOOLS_ERROR='helper installation failed'
  cp "$GUEST" "$ROOT/run/andr36oid-storage-helper" && chmod 0755 "$ROOT/run/andr36oid-storage-helper" || return 1
  STORAGE_TOOLS_READY=1
  return 0
}
write_guest_session() {
  prepare_es_config || return 1
  [ -n "${RA_REQUEST:-}" ] || container_card_tools
  if [ -z "$IMAGE" ]; then
    local sudo_path
    sudo_path=$(root_path "$ROOT" /usr/local/bin/sudo) || return 1
    mkdir -p "${sudo_path%/*}"
    # The guest already runs as root in its namespace, so sudo is a stand-in that
    # just runs the command. It MUST drop sudo's own options first: PortMaster
    # launches ports as `sudo --preserve-env=VAR,... cmd args`, and a bare
    # `exec "$@"` would try to exec the --preserve-env flag as the command, so
    # every port failed to launch. Skip leading options (consuming a value for the
    # few that take a separate one) and exec the real command.
    cat > "$sudo_path" <<'SUDO' || return 1
#!/bin/sh
while [ $# -gt 0 ]; do
  case "$1" in
    --) shift; break ;;
    -u|--user|-g|--group|-C|--close-from|-p|--prompt|-r|--role|-t|--type|-T|--command-timeout|-R|--chroot|-D|--chdir|-h|--host) shift 2; continue ;;
    -*) shift; continue ;;
    *) break ;;
  esac
done
exec "$@"
SUDO
    chmod 0755 "$sudo_path"
  fi
  # Native status daemon requires NetworkManager; derive ES indicators from the
  # shared kernel network instead, without starting another network manager.
  cat > "$ROOT/run/andr36oid-status.sh" <<'EOF'
#!/bin/sh
while :; do
  wifi=0
  if ip -o link show 2>/dev/null | grep -q wlan; then
    wifi=1
    ip -o addr show 2>/dev/null | grep -Eq 'wlan[^ ]* +inet6? ' && wifi=2
  fi
  printf '%s\n' "$wifi" > /tmp/es-wifi-state.a36
  mv /tmp/es-wifi-state.a36 /tmp/es-wifi-state
  sleep 5
done
EOF
  cat > "$ROOT/run/andr36oid-session.sh" <<'EOF'
#!/bin/sh
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export HOME=/home/ark XDG_RUNTIME_DIR=/run/user/0
handoff=$1; mute=$2; shift 2
if [ -x /run/andr36oid-content-helper ]; then
  export HM_PORTS_DIR=${A36_PORT_ROOT:-/run/andr36oid-shared-roms}/ports HM_SCRIPTS_DIR=${A36_PORT_ROOT:-/run/andr36oid-shared-roms}/ports HM_TOOLS_DIR=/roms/tools
fi
if [ "$handoff" = 1 ]; then
  # dArkOSen's ogage opens a fixed /dev/input/event0-10 list and aborts (a Rust
  # unwrap) on a node that exists but cannot be opened (ENXIO) - e.g. a stale
  # virtual uinput pad left in /dev/input. That kills the volume daemon, so the
  # volume keys do nothing in-session. Drop unopenable nodes first; ogage then
  # treats them as absent and survives. Read-only open test, no side effects.
  for _n in /dev/input/event*; do [ -e "$_n" ] || continue; ( exec 3<"$_n" ) 2>/dev/null || rm -f "$_n"; done
  if [ -x /usr/local/bin/ogage ]; then
    if [ "$mute" = 1 ]; then
      mkdir -p /run/andr36oid-muted-bin
      printf '#!/bin/sh\nexit 0\n' > /run/andr36oid-muted-bin/amixer
      chmod 0755 /run/andr36oid-muted-bin/amixer
      PATH=/run/andr36oid-muted-bin:$PATH /usr/local/bin/ogage &
    else PATH=/run/andr36oid-audio-bin:$PATH /usr/local/bin/ogage & fi
  fi
  /bin/sh /run/andr36oid-status.sh &
  if [ -x /usr/local/bin/fn_menu_watcher.sh ]; then /usr/local/bin/fn_menu_watcher.sh & fi
  if command -v dbus-daemon >/dev/null; then dbus-daemon --system --fork 2>/dev/null || true; fi
  # DavOS's own USB DAC switch (root's @reboot cron job natively). The broker
  # links /dev/snd/controlC7 as its udev rule does, only with a DAC present.
  if [ -f /run/.a36-usb-dac ] && [ "$mute" != 1 ] && [ -x /usr/local/bin/checknswitchforusbdac.sh ]; then
    # Through the same audio guards as ogage: its codec route calls go to the host.
    PATH=/run/andr36oid-audio-bin:$PATH setsid /usr/local/bin/checknswitchforusbdac.sh </dev/null >/dev/null 2>&1 &
  fi
fi
if [ -f /run/.a36-davos ]; then
  # DavOS names itself; this guest has a host name of its own.
  _h=
  { IFS= read -r _h < /etc/hostname; } 2>/dev/null || :
  case "$_h" in ''|*[!A-Za-z0-9.-]*) ;; *) [ "${#_h}" -gt 64 ] || hostname "$_h" 2>/dev/null || : ;; esac
fi
cd /home/ark 2>/dev/null || cd /
if [ "${A36_FRONTEND_LOOP:-0}" = 1 ]; then
  unset A36_FRONTEND_LOOP
  # DavOS: systemctl stop/start of EmulationStation ends only the frontend's
  # session, as systemd ends its unit; this guest, its hotkey daemons and
  # systemd-run services (DavMP3's engine) keep running and keep one dmix.
  while :; do
    rm -f /run/.a36-frontend.sid
    setsid -w /bin/sh -c 'echo "$$" > /run/.a36-frontend.sid; exec "$@"' a36-frontend "$@"
    rc=$?
    rm -f /run/.a36-frontend.sid
    while [ -f /run/.a36-es-stopped ]; do
      if [ -f /run/.a36-session-exit ] || [ -f /run/.a36-session-reboot ]; then exit "$rc"; fi
      sleep 0.1
    done
    if [ -f /run/.a36-es-start ] || [ -f /run/.a36-es-restart ]; then
      rm -f /run/.a36-es-start /run/.a36-es-restart
      # A tool may have replaced es_systems.cfg: the broker puts our launch
      # commands into it before ES reads it (watch_session_markers).
      : > /run/.a36-es-config; _n=0
      while [ -f /run/.a36-es-config ] && [ "$_n" -lt 30 ]; do sleep 0.1; _n=$((_n+1)); done
      continue
    fi
    exit "$rc"
  done
fi
exec "$@"
EOF
}
# --- DavOS session adaptations (only for a DavOS rootfs, see davos_rootfs) ---
# Its RetroArch wrappers start with `sudo chown -R ark:ark` over both
# RetroArch homes (about 2 GB). On our overlay every chown copies the file up
# into /data, so drop exactly those two lines, as dArkOSen's wrapper never had
# them (everything runs as root here). Keep the native file next to ours;
# any other wrapper text stays native.
prepare_davos_retroarch() {
  local path target original source output
  output="$ROOT/run/.a36-davos-retroarch.tmp"
  for path in /usr/local/bin/retroarch /usr/local/bin/retroarch32; do
    target=$(root_path "$ROOT" "$path") || continue
    [ -f "$target" ] && [ ! -L "$target" ] || continue
    original="$target.andr36oid-native"
    if grep -q '^# andr36oid-davos-retroarch-v1$' "$target"; then
      [ -f "$original" ] || continue
      source=$original
    else
      source=$target
    fi
    if ! awk '
      NR==1 {print; print "# andr36oid-davos-retroarch-v1"; next}
      /^sudo chown -R ark:ark \/home\/ark\/\.config\/retroarch(32)?\/ &$/ {dropped++; next}
      {print}
      END {exit !dropped}
    ' "$source" > "$output"; then
      rm -f "$output"; continue
    fi
    if [ "$source" = "$target" ]; then
      cp -p "$target" "$original.tmp" && mv -f "$original.tmp" "$original" || { rm -f "$output" "$original.tmp"; continue; }
    fi
    if ! cmp -s "$output" "$target"; then
      if cp -p "$target" "$target.a36.tmp" && cat "$output" > "$target.a36.tmp" && mv -f "$target.a36.tmp" "$target"; then
        log "davos: $path runs without its recursive chown (no 2 GB overlay copy)"
      else
        rm -f "$target.a36.tmp"
      fi
    fi
    rm -f "$output"
  done
  return 0
}
# DavMP3 starts its engine and the EmulationStation music switch with
# systemd-run so that ES's stop cannot kill them. There is no systemd here:
# run the command as a detached process in a session of its own in this
# guest. The frontend loop (session script) ends only the frontend's session
# on a stop, so these keep running and share ES's dmix; the end of the game
# system session ends them. Everything in the guest runs as root (see sudo).
install_systemd_run_shim() {
  local dst
  # Resolve the directory only and replace the entry with mv: never write
  # through a link that may point anywhere in the guest.
  dst=$(root_path "$ROOT" /usr/local/bin) || return 1
  mkdir -p "$dst" || return 1
  dst="$dst/systemd-run"
  [ ! -d "$dst" ] || return 1
  cat > "$dst.a36.tmp" <<'SHIM' || { rm -f "$dst.a36.tmp"; return 1; }
#!/bin/sh
# andr36oid subsystem systemd-run shim (written by the broker).
if [ "$(cat /proc/1/comm 2>/dev/null)" = systemd ]; then
  for client in /usr/bin/systemd-run /bin/systemd-run; do
    [ -x "$client" ] && [ ! "$client" -ef "$0" ] && exec "$client" "$@"
  done
  echo 'systemd-run: real systemd client unavailable' >&2
  exit 1
fi
foreground=0; workdir=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --) shift; break ;;
    --no-block|--quiet|-q|--collect|-G|--no-ask-password|--system|--user|--service-type=*|--unit=*|--uid=*|--gid=*|--description=*|--slice=*|--property=*|--nice=*|--on-active=*) ;;
    -u|--unit|--uid|--gid|--description|--slice|-p|--property|--nice|--service-type)
      [ "$#" -ge 2 ] || { echo "systemd-run: missing operand for $1" >&2; exit 2; }
      shift ;;
    --working-directory=*) workdir=${1#*=} ;;
    --working-directory)
      [ "$#" -ge 2 ] || { echo "systemd-run: missing operand for $1" >&2; exit 2; }
      shift; workdir=$1 ;;
    -E|--setenv)
      [ "$#" -ge 2 ] || { echo "systemd-run: missing operand for $1" >&2; exit 2; }
      shift
      case "$1" in [A-Za-z_]*=*) export "$1" ;; *) echo "systemd-run: bad environment $1" >&2; exit 2 ;; esac ;;
    --setenv=*|-E?*)
      env=${1#--setenv=}; env=${env#-E}
      case "$env" in [A-Za-z_]*=*) export "$env" ;; *) echo "systemd-run: bad environment $env" >&2; exit 2 ;; esac ;;
    --wait|-W|--pipe|-P|--pty|-t|--scope) foreground=1 ;;
    -*) echo "systemd-run: unsupported option $1" >&2; exit 2 ;;
    *) break ;;
  esac
  shift
done
[ "$#" -gt 0 ] || { echo 'systemd-run: missing command' >&2; exit 2; }
if [ -n "$workdir" ]; then cd "$workdir" || exit 1; fi
[ "$foreground" = 0 ] || exec "$@"
setsid "$@" </dev/null >/dev/null 2>&1 &
exit 0
SHIM
  chmod 0755 "$dst.a36.tmp" && mv -f "$dst.a36.tmp" "$dst" || { rm -f "$dst.a36.tmp"; return 1; }
}
# A USB audio card present at session start gets the guest's default dmix,
# and DavOS's own switch script (its volume follows the codec, as natively).
# The codec route and night-mute guards stay as they are.
davos_usb_audio_card() {
  local card index
  for card in /proc/asound/card[1-9]*; do
    [ -f "$card/usbid" ] || continue
    index=${card#/proc/asound/card}
    case "$index" in ''|*[!0-9]*) continue ;; esac
    [ -e "/dev/snd/controlC$index" ] && ls /dev/snd/pcmC"$index"D*p >/dev/null 2>&1 || continue
    printf '%s\n' "$index"; return 0
  done
  return 1
}
prepare_davos_usb_audio() {
  local card=0 node
  rm -f "$ROOT/run/.a36-usb-dac"
  # Only our link; a USB card that is card 7 itself keeps its real node.
  [ ! -L "$ROOT/dev/snd/controlC7" ] || rm -f "$ROOT/dev/snd/controlC7"
  if [ "$HANDOFF" = 1 ] && ! subsystem_muted && card=$(davos_usb_audio_card); then
    for node in /dev/snd/controlC"$card" /dev/snd/pcmC"$card"D*; do
      [ -c "$node" ] || continue
      [ -e "$ROOT$node" ] || add_dev "${node#/dev/}" || { card=0; break; }
      chmod 0666 "$ROOT$node" 2>/dev/null || :
    done
  else
    card=0
  fi
  # The guest's own script may have left another card in its config.
  AUDIO_CARD=$card
  prepare_guest_audio || { AUDIO_CARD=0; return 1; }
  AUDIO_CARD=0
  [ "$card" != 0 ] || return 0
  [ "$card" = 7 ] || ln -s "controlC$card" "$ROOT/dev/snd/controlC7" || return 1
  printf '%s\n' "$card" > "$ROOT/run/.a36-usb-dac" || return 1
  log "davos: USB audio card $card plays the game system's sound"
}
# Unplugged during the session: drop the link, as udev would; the guest
# script then switches back to the codec.
follow_davos_usb_audio() {
  local card
  [ -f "$ROOT/run/.a36-usb-dac" ] && read -r card < "$ROOT/run/.a36-usb-dac" || return 0
  [ ! -f "/proc/asound/card$card/usbid" ] || return 0
  [ ! -L "$ROOT/dev/snd/controlC7" ] || rm -f "$ROOT/dev/snd/controlC7"
  rm -f "$ROOT/run/.a36-usb-dac"
  log "davos: USB audio card $card removed; sound returns to the console"
}
# Per-game emulator choices live in the shared card's lists and name the
# system that set them. ES runs an unknown name as given (checked on DavOS:
# /usr/local/bin/<name> not found, instant return), so map the other system's
# names (DavOS <-> dArkOSen); the card's text stays unchanged.
# Changed in the session's own upper like the RetroArch wrapper above: a
# marker line says the file is ours, any later edit in the guest is kept,
# the native file stays beside it, and the image itself never changes.
# Raise the number when the text below changes: older ones are then rebuilt.
A36_ALIAS_MARK='# andr36oid-emulator-alias-v2'
emulator_alias_command() {
  local name=$1 target=$2 dir link
  root_file "$ROOT" "/usr/local/bin/$target" || return 0
  # Resolve the directory only: the name may be an old link into /run.
  dir=$(root_path "$ROOT" /usr/local/bin) || return 0
  link="$dir/$name"
  if [ -L "$link" ]; then
    # Sessions before v1 linked into the session's /run; replace only those.
    [ "$(readlink "$link")" = "/run/andr36oid-emulator-alias/$name" ] || return 0
    rm -f "$link" || return 0
  elif [ -e "$link" ]; then
    grep -q '^# andr36oid-emulator-alias-v' "$link" && ! grep -qxF -- "$A36_ALIAS_MARK" "$link" || return 0
  fi
  printf '#!/bin/sh\n%s\n# The other system names %s %s.\nexec /usr/local/bin/%s "$@"\n' "$A36_ALIAS_MARK" "$name" "$target" "$target" > "$link.a36.tmp" &&
    chmod 0755 "$link.a36.tmp" && mv -f "$link.a36.tmp" "$link" || { rm -f "$link.a36.tmp"; return 0; }
  log "emulator names: /usr/local/bin/$name runs $target"
}
emulator_alias_script() {
  # path, required text, absent text, line added after the interpreter line
  local target output source
  target=$(root_path "$ROOT" "$1") || return 0
  [ -f "$target" ] && [ ! -L "$target" ] || return 0
  source=$target
  # Ours already (maybe edited since in the guest): leave it as it is.
  ! grep -qxF -- "$A36_ALIAS_MARK" "$target" || return 0
  # An older version of ours is rebuilt from the native copy.
  if grep -q '^# andr36oid-emulator-alias-v' "$target"; then source="$target.andr36oid-native"; [ -f "$source" ] || return 0; fi
  grep -q -- "$2" "$source" && ! grep -q -- "$3" "$source" || return 0
  head -n 1 "$source" | grep -q '^#!' || return 0
  output="$target.a36.tmp"
  [ "$source" != "$target" ] || { cp -p "$target" "$target.andr36oid-native.tmp" && mv -f "$target.andr36oid-native.tmp" "$target.andr36oid-native"; } || {
    rm -f "$target.andr36oid-native.tmp"; return 0; }
  if cp -p "$source" "$output" &&
     { head -n 1 "$source"; printf '%s\n%s\n' "$A36_ALIAS_MARK" "$4"; tail -n +2 "$source"; } > "$output" &&
     mv -f "$output" "$target"; then
    log "emulator names: $1 also takes $3"
  else
    rm -f "$output"
  fi
  return 0
}
prepare_davos_emulator_aliases() {
  emulator_alias_command duckstation-standalone davstation
  emulator_alias_script /usr/local/bin/dreamcast.sh '"davcast"' 'standalone-Flycast' \
    'if [ "$1" = standalone-Flycast ]; then shift; set -- davcast "$@"; fi # andr36oid: dArkOSen per-game choice'
  emulator_alias_script /usr/local/bin/psp.sh '"davpsp"' 'standalone-2021' \
    'case "$1" in standalone|standalone-vulkan|standalone-2021|standalone-2021-vulkan) shift; set -- davpsp "$@" ;; esac # andr36oid: dArkOSen per-game choice'
  return 0
}
prepare_darkosen_emulator_aliases() {
  emulator_alias_command davstation duckstation-standalone
  emulator_alias_script /usr/local/bin/dreamcast.sh 'standalone-Flycast' '"davcast"' \
    'if [ "$1" = davcast ]; then shift; set -- standalone-Flycast "$@"; fi # andr36oid: DavOS per-game choice'
  emulator_alias_script /usr/local/bin/ppsspp.sh '"standalone-2021"' '"davpsp"' \
    'if [ "$1" = davpsp ]; then shift; set -- standalone "$@"; fi # andr36oid: DavOS per-game choice'
  return 0
}
# Owner ruling 2026-12-22: DavOS's own updater (ES "Update", which downloads
# and runs an update script as root) must not run in our sessions. Updating
# DavOS means a new image on the card. Replace the script in this image's
# upper with a short notice; the native one stays beside it, the image itself
# does not change. An older notice of ours (marker) is replaced when it differs.
prepare_davos_update_notice() {
  local dir target
  dir=$(root_path "$ROOT" /usr/local/bin) || return 0
  target="$dir/Update.sh"
  [ -f "$target" ] && [ ! -L "$target" ] || return 0
  grep -q '^# andr36oid-davos-update-v' "$target" || {
    cp -p "$target" "$target.andr36oid-native.tmp" && mv -f "$target.andr36oid-native.tmp" "$target.andr36oid-native" || {
      rm -f "$target.andr36oid-native.tmp"; return 0; }
  }
  if cp -p "$target" "$target.a36.tmp" && cat > "$target.a36.tmp" <<'UPDATE'; then
#!/bin/sh
# andr36oid-davos-update-v1
# Written by andr36oid. DavOS's own updater is kept as Update.sh.andr36oid-native.
# ES keeps the screen while this runs, so step it aside like a tool does:
# a detached copy stops ES, shows the notice on the console, starts ES again.
PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
if [ "${A36_UPDATE_NOTICE:-}" != 1 ]; then
  echo 'andr36oid: DavOS updates come as a new image on the SD card; the in-system updater is off.'
  A36_UPDATE_NOTICE=1 setsid /bin/sh "$0" </dev/null >/dev/null 2>&1 &
  exit 0
fi
systemctl stop emulationstation
# Draw on the framebuffer: the console's own text does not reach this screen.
# Python standard library and the guest's console font only.
python3 - 6 "Updates from inside DavOS are off in andr36oid." "" \
  "To update DavOS, put the new DavOS image" "on your SD card." <<'PY' || sleep 6
import fcntl, glob, gzip, os, struct, sys, time
secs, lines = float(sys.argv[1]), sys.argv[2:]
fonts = sorted(glob.glob('/usr/share/consolefonts/*Terminus*22x11*.psf.gz')) + sorted(glob.glob('/usr/share/consolefonts/*.psf.gz'))
data = gzip.open(fonts[0]).read()
if data[:4] == b'\x72\xb5\x4a\x86':
    hsize, _, count, size, h, w = struct.unpack_from('<6I', data, 8)
    glyphs = data[hsize:]
elif data[:2] == b'\x36\x04':
    count, size, h, w = 256 * (2 if data[2] & 1 else 1), data[3], data[3], 8
    glyphs = data[4:]
else:
    raise SystemExit(1)
fd = os.open('/dev/fb0', os.O_RDWR)
v = fcntl.ioctl(fd, 0x4600, bytes(160))
xres, yres, _, _, _, yoff, bpp = struct.unpack_from('<7I', v)
line = struct.unpack_from('<I', fcntl.ioctl(fd, 0x4602, bytes(80)), 48)[0]
if bpp not in (16, 32):
    raise SystemExit(1)
px = bpp // 8
white = b'\xff' * px
buf = bytearray(line * yres)
row = (w + 7) // 8
top = max(0, (yres - len(lines) * h * 3 // 2) // 2)
for n, text in enumerate(lines):
    x0 = max(0, (xres - len(text) * w) // 2)
    y0 = top + n * h * 3 // 2
    for i, ch in enumerate(text):
        c = ord(ch) if ord(ch) < count else ord('?')
        g = glyphs[c * size:(c + 1) * size]
        for y in range(h):
            for x in range(w):
                if g[y * row + x // 8] & (0x80 >> (x % 8)):
                    X, Y = x0 + i * w + x, y0 + y
                    if X < xres and Y < yres:
                        o = Y * line + X * px
                        buf[o:o + px] = white
os.pwrite(fd, bytes(buf), yoff * line)
time.sleep(secs)
os.pwrite(fd, bytes(line * yres), yoff * line)
PY
systemctl start emulationstation
exit 0
UPDATE
    if cmp -s "$target.a36.tmp" "$target"; then rm -f "$target.a36.tmp"; return 0; fi
    mv -f "$target.a36.tmp" "$target" || { rm -f "$target.a36.tmp"; return 0; }
    log 'davos: ES Update shows a notice (update by a new image on the card)'
  else
    rm -f "$target.a36.tmp"
  fi
  return 0
}
# Owner ruling 2026-12-22: hide ES's Bluetooth menu; pads paired in Android
# already work in the game system and the guest cannot reach the radio.
prepare_davos_es_settings() {
  local file
  file=$(root_path "$ROOT" /home/ark/.emulationstation/es_settings.cfg) || return 0
  [ ! -L "$file" ] && [ -d "${file%/*}" ] || return 0
  if [ ! -f "$file" ]; then
    printf '<?xml version="1.0"?>\n<bool name="ShowBluetooth" value="false" />\n' > "$file" || return 0
  else
    # Touch only that one setting; a file of any other shape stays as it is.
    cp -p "$file" "$file.a36.tmp" || { rm -f "$file.a36.tmp"; return 0; }
    if awk -v new='<bool name="ShowBluetooth" value="false" />' '
        {line[NR]=$0; if ($0 ~ /[^ \t\r]/) last=NR
         if (index($0, "\"ShowBluetooth\"")) known=1
         if ($0 ~ /<config/) rooted=1
         if (!close_at && $0 ~ /^[ \t]*<\/config>[ \t\r]*$/) close_at=NR
         n+=gsub(/<bool name="ShowBluetooth" value="[^"]*" *\/>/, new, line[NR])}
        END {
          if (!n) {
            if (known) exit 1
            if (close_at) line[close_at]=new "\n" line[close_at]
            else if (!rooted && last && line[last] ~ /\/>[ \t\r]*$/) line[last]=line[last] "\n" new
            else exit 1
          }
          for (i=1; i<=NR; i++) print line[i]
        }' "$file" > "$file.a36.tmp" && ! cmp -s "$file.a36.tmp" "$file"; then
      mv -f "$file.a36.tmp" "$file" || { rm -f "$file.a36.tmp"; return 0; }
    else
      rm -f "$file.a36.tmp"; return 0
    fi
  fi
  log 'davos: ES Bluetooth menu hidden (pair in Android)'
}
prepare_davos_session() {
  : > "$ROOT/run/.a36-davos" || return 1
  # A parked stage keeps /tmp; no DavMP3 runs before the frontend does.
  rm -f "$ROOT"/tmp/davmp3-brightness-* 2>/dev/null
  install_systemd_run_shim || log 'davos: systemd-run shim not installed'
  prepare_davos_retroarch
  prepare_davos_emulator_aliases
  prepare_davos_update_notice
  prepare_davos_es_settings
  prepare_davos_usb_audio || log 'davos: could not prepare the audio device choice'
  if [ "$cmd" = start ] && [ "$SESSION_MODE" = wrapper ] && root_file "$ROOT" /usr/bin/setsid; then
    A36_FRONTEND_LOOP=1
  fi
  return 0
}
run_in_subsystem() {
  local video=dummy mode=generic keys=quiet mute=0
  [ "$HANDOFF" = 0 ] || { video=kmsdrm; keys=hotkeys; }
  [ -n "$IMAGE" ] || mode=native
  [ "$(getprop persist.andr36oid.subsystem.hotkeys)" != 0 ] || keys=quiet
  subsystem_muted && mute=1
  write_guest_session || return 1
  if [ "$SESSION_MODE" = systemd ]; then
    mode=init; [ -n "$IMAGE" ] || mode=native-init
  else
    set -- /bin/sh /run/andr36oid-session.sh "$HANDOFF" "$mute" "$@"
  fi
  PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    HOME=/home/ark TERM=linux XDG_RUNTIME_DIR=/run/user/0 \
    A36_CONTENT_VIEW=1 A36_PORT_ROOT="${PORT_ROOT:-}" A36_STORAGE_READY="${STORAGE_TOOLS_READY:-0}" \
    A36_FRONTEND_LOOP="${A36_FRONTEND_LOOP:-0}" \
    ALSA_TMPDIR=/run/alsa TMPDIR=/tmp SDL_VIDEODRIVER="$video" \
    SDL_VIDEO_EGL_DRIVER=libEGL.so SDL_KMSDRM_REQUIRE_DRM_MASTER="$HANDOFF" \
    "$GUEST" "$ROOT" "$mode" "$keys" -- "$@"
}

# Preserve the Android mixer controls touched by the guest and handoff broker.
capture_guest_mixer() {
  if ! "$GUEST" --capture-mixer > "$STATE/session.mixer.tmp"; then
    log "could not capture validated mixer scalars; refusing hardware handoff"
    rm -f "$STATE/session.mixer.tmp"
    return 1
  fi
  mv "$STATE/session.mixer.tmp" "$STATE/session.mixer"
}
restore_guest_mixer() {
  local control value failed=0
  [ -f "$STATE/session.mixer" ] || return 0
  while IFS="$(printf '\t')" read -r control value; do
    case "$control" in
      "Playback Path") tinymix -D 0 "$control" "$value" >/dev/null 2>&1 || { log "could not restore $control"; failed=1; } ;;
      "Playback Hardware Master Switch")
        case "$value" in On) value=1;; Off) value=0;; 0|1) ;; *) failed=1; continue;; esac
        tinymix -D 0 "$control" "$value" >/dev/null 2>&1 || { log "could not restore $control"; failed=1; } ;;
      "Master Playback Volume"|"Playback Volume")
        case "$value" in ''|*[!0-9' ']*) failed=1; continue;; esac
        # Only validated numeric mixer channels are split into separate arguments.
        tinymix -D 0 "$control" $value >/dev/null 2>&1 || { log "could not restore $control"; failed=1; } ;;
      *) failed=1 ;;
    esac
  done < "$STATE/session.mixer"
  [ "$failed" = 0 ] || return 1
  rm -f "$STATE/session.mixer" "$STATE/session.hw-master"
}

# Only brightness is delegated writable sysfs; governors, regulators and block
# devices remain read-only. Snapshot before exposing it to the guest.
prepare_guest_hardware() {
  [ "$HANDOFF" = 1 ] || return 0
  local node real
  capture_guest_mixer || return 1
  # Gamma snapshot is cosmetic (restores dArkOSen's LUT tweaks on return). Some
  # panels' DRM drivers reject the legacy GETGAMMA ioctl (EFAULT); that must not
  # block the handoff. Best-effort: on failure skip it and leave no stale snapshot.
  display_exec 2 "$GUEST" --save-gamma "$STATE/session.gamma" ||
    { log "could not snapshot display gamma; continuing without it"; rm -f "$STATE/session.gamma"; }
  : > "$STATE/session.brightness"
  for node in /sys/class/backlight/*/brightness; do
    [ -f "$node" ] || continue
    real=$(readlink -f "$node") || return 1
    printf '%s %s\n' "$real" "$(cat "$node")" >> "$STATE/session.brightness"
    if ! mounted_at "$ROOT$real" || ! grep -Fxq "$ROOT$real" "$STATE/session.mounts"; then
      "$GUEST" --bind "$real" "$ROOT$real" || return 1
      track_mount "$ROOT$real" || return 1
    fi
  done
  prepare_live_backlight || return 1
  if [ "${A36_DIRECT_BOOT:-0}" != 1 ]; then
    levels_snapshot_backlight || return 1
    if ! subsystem_muted; then
      levels_music_plan > "$STATE/levels.music.plan" || return 1
    fi
    : > "$ROOT/run/.a36-host-levels"
  fi
}
restore_guest_hardware() {
  local node value target level setting failed=0 brightness_failed=0
  restore_guest_mixer || failed=1
  if [ -f "$STATE/session.gamma" ]; then
    if [ "$DID_HANDOFF" = 1 ]; then
      if display_exec 2 "$GUEST" --restore-gamma "$STATE/session.gamma"; then
        rm -f "$STATE/session.gamma"
      else
        log "could not restore display gamma"; failed=1
      fi
    else
      rm -f "$STATE/session.gamma"
    fi
  fi
  if [ -f "$STATE/session.brightness" ]; then
    while read -r node value; do
      case "$node" in /sys/devices/*/brightness) ;; *) brightness_failed=1; continue;; esac
      if [ -s "$STATE/levels.brightness.return" ] &&
         read -r target level setting < "$STATE/levels.brightness.return" &&
         [ "$node" = "$target" ]; then
        value=$level
      fi
      case "$value" in ''|*[!0-9]*) brightness_failed=1; continue;; esac
      printf '%s\n' "$value" > "$node" || { log "could not restore brightness"; brightness_failed=1; }
    done < "$STATE/session.brightness"
    if [ "$brightness_failed" = 0 ]; then
      rm -f "$STATE/session.brightness" "$STATE/session.live-brightness"
    else failed=1; fi
  fi
  return "$failed"
}
