#!/system/bin/sh
# Memory at 928 MHz while the console starts (measured in boot-ram-oc-20261202: about
# 3.4 s sooner to boot_completed on the R36 Ultra). Never on the console's first start,
# which writes the most (setup, app compiling) and has no package list yet.
#
#   andr36oid-boot-ramoc.sh start   init, load_persist_props_action, before the hotfixes
#   andr36oid-boot-ramoc.sh done    init, sys.boot_completed=1 (exec_background)
#
# persist.andr36oid.kt.boot_ram_oc   1 enables this on the next start. Default off.
# persist.andr36oid.boot_ram_oc.state
#   ""          no start at 928 MHz is under way
#   "trying"    written (init writes persistent properties to /data at once) BEFORE the
#               clock goes up; still there at the next start = that start never reached
#               boot_completed
#   "settling"  boot_completed reached, clock back to normal, cleared 20 s later; a clean
#               restart clears it too (rc: on shutdown), a crash in those 20 s counts
# persist.andr36oid.boot_ram_oc.since  when and which boot set it (for the record)
# persist.andr36oid.boot_ram_oc.off  the last automatic switch-off reason
#
# Anything unexpected (no 928 MHz on this kernel or DTB, a write the kernel refuses, a
# speed the memory does not take, a marker that cannot be written) leaves the default
# memory policy and changes nothing else. The user's own memory overclock (Settings,
# counted per boot) is not touched: "done" only puts back the values "start" wrote.

D=${BOOTOC_DMC:-/sys/class/devfreq/dmc}
SAVED=${BOOTOC_SAVED:-/dev/andr36oid-boot-ramoc}
PACKAGES=${BOOTOC_PACKAGES:-/data/system/packages.xml}
OC=928000000
ENABLED_PROP=persist.andr36oid.kt.boot_ram_oc
SETTLE=20
TAG=andr36oid-boot-ramoc

say() { log -t $TAG "$*"; }
stamp() { echo "$(date +%Y-%m-%dT%H:%M:%S) $(cut -c1-8 /proc/sys/kernel/random/boot_id)"; }

start() {
	local state supported min max cur
	supported=0
	if grep -qw "$OC" "$D/overclock_frequencies" 2>/dev/null &&
		grep -qw "$OC" "$D/available_frequencies" 2>/dev/null; then
		supported=1
	fi
	setprop sys.andr36oid.kt.boot_ram_supported "$supported"
	state=$(getprop persist.andr36oid.boot_ram_oc.state)
	case $state in
	trying|settling)
		setprop persist.andr36oid.boot_ram_oc.off "start at 928 MHz did not finish ($state, $(getprop persist.andr36oid.boot_ram_oc.since))"
		setprop "$ENABLED_PROP" 0
		if [ "$(getprop "$ENABLED_PROP")" = 0 ]; then
			setprop persist.andr36oid.boot_ram_oc.state ""
		fi
		say "the last start at 928 MHz did not finish: default memory clock from now on"
		return 0 ;;
	esac
	[ "$(getprop "$ENABLED_PROP")" = 1 ] || return 0
	[ "$supported" = 1 ] || return 0
	case $(getprop persist.andr36oid.kt.paused) in 1|crash) return 0 ;; esac
	[ "$(getprop ro.boot.andr36oid_safe)" != 1 ] || return 0
	[ -e "$PACKAGES" ] || { say "first start of this console: default memory clock"; return 0; }
	IFS= read -r min < "$D/min_freq" && IFS= read -r max < "$D/max_freq" &&
		echo "$min $max" > "$SAVED" || { say "cannot save the default memory policy"; return 0; }
	setprop persist.andr36oid.boot_ram_oc.since "$(stamp)"
	setprop persist.andr36oid.boot_ram_oc.state trying
	if [ "$(getprop persist.andr36oid.boot_ram_oc.state)" != trying ]; then
		rm -f "$SAVED"
		say "no marker, not raising"
		return 0
	fi
	# max first: a minimum above the maximum would be clamped
	if echo $OC > "$D/max_freq" && echo $OC > "$D/min_freq"; then
		IFS= read -r cur < "$D/cur_freq"
	fi
	case $cur in
	92[0-9][0-9][0-9][0-9][0-9][0-9][0-9]) say "memory at $cur Hz until the start is done" ;;
	*)	echo "$min" > "$D/min_freq"; echo "$max" > "$D/max_freq"; rm -f "$SAVED"
		setprop persist.andr36oid.boot_ram_oc.state ""
		say "the memory did not take 928 MHz (now $cur Hz), default clock" ;;
	esac
}

done_() {
	local smin smax min max
	[ "$(getprop persist.andr36oid.boot_ram_oc.state)" = trying ] || return 0
	if [ -r "$SAVED" ] && read -r smin smax < "$SAVED"; then
		IFS= read -r min < "$D/min_freq"
		IFS= read -r max < "$D/max_freq"
		# only our own values: a profile or the user's choice set since then wins
		[ "$min" != $OC ] || echo "$smin" > "$D/min_freq"
		[ "$max" != $OC ] || echo "$smax" > "$D/max_freq"
		rm -f "$SAVED"
	fi
	setprop persist.andr36oid.boot_ram_oc.state settling
	sleep ${BOOTOC_SETTLE:-$SETTLE}
	[ "$(getprop persist.andr36oid.boot_ram_oc.state)" = settling ] &&
		setprop persist.andr36oid.boot_ram_oc.state ""
	say "start at 928 MHz finished"
}

case $1 in
start) start ;;
done) done_ ;;
esac
exit 0
