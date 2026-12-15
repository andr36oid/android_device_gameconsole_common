# shellcheck shell=ksh
# Settings backup, part of andr36oid-savebackup.sh: one archive on EASYROMS with what makes a
# console the user's own. Not in it: passwords (Wi-Fi, accounts, SSH keys), and what belongs to
# one console's hardware: clocks, screen, sleep, lights. Kernel Tweaks has its own export.
#
# A restore unpacks into a folder of ours first and takes out only what these lists name, so an
# archive from elsewhere cannot put files anywhere else.

SC_APPS=${SC_APPS:-/data/user/0}
SC_FILES="Android/data/com.retroarch/files/retroarch.cfg
Android/data/com.retroarch/files/retroarch-core-options.cfg
Android/data/org.ppsspp.ppsspp/files/PSP/SYSTEM/ppsspp.ini
Android/data/org.ppsspp.ppsspp/files/PSP/SYSTEM/controls.ini"
SC_DIRS="Android/data/com.retroarch/files/config RetroArch/config"
SC_PREFS="yasaburo buttonmapper gamecomfort storagecare perfoverlay usbmode playtime keyboard dpadplayer guide look"
SC_PROPS="ui_sounds rumble_strength yasaburo.pet_items yasaburo.pet_poc yasaburo.story_percent yasaburo.story_stage yasaburo.story_thought subsystem_autosync sync.at_boot sync.on_session"
SC_SETTINGS="system/font_scale system/haptic_feedback_enabled system/sound_effects_enabled system/screen_off_timeout system/time_12_24 system/pointer_speed secure/theme_customization_overlay_packages secure/sysui_qs_tiles secure/night_display_auto_mode secure/night_display_color_temperature global/andr36oid_close_apps_on_game"

# settings_backup EASYROMS: prints nothing, 0 when the archive is on the card
settings_backup() {
	local w="$DIR/settings" f p a out="$1/andr36oid-settings.tar.gz" v
	rm -rf "$w"; mkdir -p "$w/media" "$w/apps" || return 1
	echo "andr36oid settings 1" >"$w/version"
	echo "$SC_FILES" | while IFS= read -r f; do
		[ -f "$MEDIA/$f" ] && mkdir -p "$w/media/${f%/*}" && cp "$MEDIA/$f" "$w/media/$f"
	done
	for f in $SC_DIRS; do
		[ -d "$MEDIA/$f" ] && mkdir -p "$w/media/${f%/*}" && cp -r "$MEDIA/$f" "$w/media/${f%/*}/"
	done
	for a in $SC_PREFS; do
		p="$SC_APPS/org.andr36oid.$a"
		[ -d "$p/shared_prefs" ] && mkdir -p "$w/apps/$a" && cp -r "$p/shared_prefs" "$w/apps/$a/"
	done
	if [ -d "$SC_APPS/org.andr36oid.yasaburo/databases" ]; then
		cp -r "$SC_APPS/org.andr36oid.yasaburo/databases" "$w/apps/yasaburo/"
	fi
	for p in $SC_PROPS; do
		v=$(getprop "persist.andr36oid.$p" </dev/null 2>/dev/null); [ -z "$v" ] || printf '%s %s\n' "$p" "$v"
	done >"$w/props"
	for p in $SC_SETTINGS; do
		v=$(settings get "${p%%/*}" "${p#*/}" </dev/null 2>/dev/null)
		case $v in ''|null) ;; *) printf '%s %s\n' "$p" "$v" ;; esac
	done >"$w/settings"
	# whole before it takes the old one's place, which stays as .old
	tar -czf "$out.part" -C "$w" . && tar -tzf "$out.part" >/dev/null 2>&1 || { rm -f "$out.part"; rm -rf "$w"; return 1; }
	[ ! -f "$out" ] || mv -f "$out" "$1/andr36oid-settings.old.tar.gz"
	mv -f "$out.part" "$out"; rm -rf "$w"
}

# put SOURCE TARGET LIKE: replaces a file or folder, owned like LIKE
sc_put() {
	[ -e "$1" ] || return 0
	[ -d "$3" ] || return 0
	rm -rf "$2"; mkdir -p "${2%/*}"; cp -r "$1" "$2" || return 1
	chown -R "$(stat -c %u:%g "$3")" "$2" 2>/dev/null
	if [ -d "$2" ]; then find "$2" -type d -exec chmod 0771 {} +; find "$2" -type f -exec chmod 0660 {} +; else chmod 0660 "$2"; fi
	testing || chcon -hR "$(stat -c %C "$3")" "$2" 2>/dev/null
	return 0
}

# settings_restore EASYROMS: 0 when everything in the archive is in place. Restart afterwards.
settings_restore() {
	local w="$DIR/settings" in="$1/andr36oid-settings.tar.gz" f a p v k
	[ -f "$in" ] || return 2
	rm -rf "$w"; mkdir -p "$w" || return 1
	tar -xzf "$in" -C "$w" --no-same-owner 2>/dev/null || { rm -rf "$w"; return 1; }
	# no links: they could lead a copy astray
	if [ "$(cat "$w/version" 2>/dev/null)" != "andr36oid settings 1" ] || [ -n "$(find "$w" ! -type f ! -type d | head -n 1)" ]; then
		rm -rf "$w"; return 1
	fi
	testing || for p in com.retroarch org.ppsspp.ppsspp; do am force-stop "$p" </dev/null >/dev/null 2>&1; done
	echo "$SC_FILES" | while IFS= read -r f; do sc_put "$w/media/$f" "$MEDIA/$f" "$MEDIA/${f%/*}"; done
	for f in $SC_DIRS; do sc_put "$w/media/$f" "$MEDIA/$f" "$MEDIA/${f%/*}"; done
	while read -r k v; do
		case " $SC_PROPS " in *" $k "*) setprop "persist.andr36oid.$k" "$v" ;; esac
	done <"$w/props"
	while read -r k v; do
		case " $SC_SETTINGS " in *" $k "*) settings put "${k%%/*}" "${k#*/}" "$v" </dev/null >/dev/null 2>&1 ;; esac
	done <"$w/settings"
	# The apps last and stopped, or they write their old settings back
	for a in $SC_PREFS; do
		p="$SC_APPS/org.andr36oid.$a"
		[ -d "$w/apps/$a" ] || continue
		testing || am force-stop "org.andr36oid.$a" </dev/null >/dev/null 2>&1
		sc_put "$w/apps/$a/shared_prefs" "$p/shared_prefs" "$p"
		[ "$a" != yasaburo ] || sc_put "$w/apps/$a/databases" "$p/databases" "$p"
		# The launcher comes back by itself: once more, before it saves what it had in mind
		testing || am force-stop "org.andr36oid.$a" </dev/null >/dev/null 2>&1
	done
	rm -rf "$w"
}
