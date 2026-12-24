#!/system/bin/sh
# shellcheck shell=ksh
#
# andr36oid-report: saves a problem report (logs, kernel log, the previous start's
# logs, system state) as one .zip on the BOOT drive of the SD card (FAT, the drive
# every PC sees), else on EASYROMS, else in the internal Download folder. Runs as
# root because dmesg, tombstones and pstore need it. Personal things are taken out
# before saving (scrub below); README.txt in the zip says what is in it.
#
# Started in these modes:
#   (no argument)  by the Problem report page (Settings > System) through ctl.start
#   boot           by init at every start (post-fs-data). Does nothing unless BOOT
#                  has a file make-report.txt: then it deletes the file, waits for
#                  the start to finish (or 5 minutes) and saves a report. For
#                  consoles whose buttons or screen don't work (make the file on a PC).
#   startlog       by init at every start (post-fs-data). Sleeps until the start is
#                  done and then ends. Only when Android hasn't finished starting
#                  after 5 minutes (20 on the first start of a card or of a new
#                  version), it saves a small start log on BOOT for the endless boot logo case, see
#                  startlog_mode.
#   boottiming     by init on sys.andr36oid.boot_success=1. Keeps the latest
#                  timing snapshot and a rolling boot budget, once per kernel boot.
#
# Talks to the app through /data/misc/andr36oid-report:
#   note.txt  what the user typed (optional, written by the app)
#   errdetect what went wrong, written by an andr36oid service that hit an error (the
#             eMMC installer) just before it starts this: the report is named
#             report-<date>-ERRDETECT and says that instead of the note
#   status    one line: "running <step> <steps> <name>", "done <where>" or "error <why>"
#
# REPORT_* variables are only for the test on a PC (tests/test-report.sh).

DIR=/data/misc/andr36oid-report
STEPS=8
NAME=report-$(date +%Y%m%d-%H%M%S)
WORK=$DIR/$NAME
MODE=${1:-app}
ERRDETECT=
if [ "$MODE" = app ] && [ -s "$DIR/errdetect" ]; then
	ERRDETECT=$(head -c 4096 "$DIR/errdetect")
	NAME=$NAME-ERRDETECT
	WORK=$DIR/$NAME
fi
[ "$MODE" = app ] && rm -f "$DIR/errdetect"
BOOT_MNT=${REPORT_BOOT_MNT:-/mnt/andr36oid-report-boot}
BOOT_DEVS=${REPORT_BOOT_DEVS:-"/dev/block/by-name/BOOT /dev/block/platform/ff370000.dwmmc/by-name/BOOT /dev/block/mmcblk0p1"}
# BOOT of andr36oid installed on the built-in eMMC, looked at from an SD start
EMMC_BOOT_DEV=${REPORT_EMMC_BOOT_DEV:-/dev/block/platform/ff390000.dwmmc/by-name/BOOT}
# a folder that stands in for BOOT in the test (nothing is mounted then)
BOOT_TEST=${REPORT_TEST_BOOT:-}
# BOOT keeps this much free after the report (kernel and DTB updates need room)
BOOT_KEEP_KB=32768
# reports kept on BOOT, the oldest go
BOOT_KEEP_REPORTS=3
# boot mode: how long to wait for the start to finish, then for things to settle
BOOT_WAIT=${REPORT_BOOT_WAIT:-300}
SETTLE=${REPORT_SETTLE:-30}
LOCK=${REPORT_LOCK:-/dev/andr36oid-report.lock}
# one BOOT user at a time, see boot_lock
BOOT_LOCK=${REPORT_BOOT_LOCK:-/dev/andr36oid-boot.lock}
BOOT_LOCK_WAIT=${REPORT_BOOT_LOCK_WAIT:-30}
ROM_FOLDERS=/system/etc/gameconsole/rom-folders.txt
# startlog mode: how long a start may take, normal and first start (the first start
# of a card sets up every app); how often to look
START_WAIT=${REPORT_START_WAIT:-300}
START_WAIT_FIRST=${REPORT_START_WAIT_FIRST:-1200}
START_STEP=${REPORT_START_STEP:-10}
# start logs kept on BOOT, the oldest go
START_KEEP=3
# made in RAM: /data may be what is broken
START_WORK=${REPORT_START_WORK:-/dev/andr36oid-startlog}
# where a start log goes when BOOT can't be written; the next report takes it along
START_KEPT=$DIR/start-logs
# the version that last finished starting; a new one gets the long limit too
START_BUILD=$DIR/start-build
# a make-report.txt start-up report is coming, which also saves after 5 minutes
START_PENDING=${REPORT_START_PENDING:-/dev/andr36oid-report.pending}
# Separate from app/startlog work and locks; /dev clears on a kernel reboot.
TIMING_WORK=${REPORT_TIMING_WORK:-/dev/andr36oid-boottiming}
# seconds between that snapshot and writing it out (the service's timeout_period is longer)
TIMING_SETTLE=${REPORT_TIMING_SETTLE:-90}
BOOT=
BOOT_RW=
BOOT_MOUNTED=

log() {
	/system/bin/log -t andr36oid-report "$*"
}

status() {
	echo "$*" >"$DIR/status.tmp"
	chown system:system "$DIR/status.tmp"
	chmod 0660 "$DIR/status.tmp"
	mv -f "$DIR/status.tmp" "$DIR/status"
	case "$*" in done*|error*|"running 1 "*) /system/bin/content call --uri content://org.andr36oid.report.launcher --method changed >/dev/null 2>&1 || true ;; esac
}

step() {
	status "running $1 $STEPS $2"
}

# cap <bytes> : pass at most this much through, so one runaway log can't fill the card
cap() {
	head -c "$1"
}

# A single sysfs value, including ones used inside summary lines.
read_value() {
	timeout 5 cat "$1" 2>/dev/null </dev/null | cap 4096
}

# run <file> <timeout s> <command...> : saves the output of a command, never hangs
run() {
	local f=$1 t=$2
	shift 2
	{
		echo "\$ $*"
		timeout "$t" "$@" 2>&1 </dev/null
	} | cap 8388608 >>"$WORK/$f"
	echo >>"$WORK/$f"
}

# show <file> <path...> : appends files with their names (sysfs, proc). Each read
# gets 5 seconds: some sysfs files wait, /sys/power/wakeup_count for as long as a
# wakeup event is in progress, which kept the report hanging on an L35 clone.
show() {
	local f=$1 p
	shift
	for p in "$@"; do
		[ -r "$p" ] || continue
		[ -d "$p" ] && continue
		{
			echo "== $p"
			timeout 5 cat "$p" 2>&1 </dev/null | cap 1048576
			echo
		} >>"$WORK/$f"
	done
}

# ---- BOOT (partition 1, FAT) ----

# boot_lock <seconds> ; the same in andr36oid-report.sh, andr36oid-dtbhint.sh,
# andr36oid-ktweaks.sh and andr36oid-cardsetup.sh. The start-up helpers take turns
# with BOOT: Linux won't
# mount it a second time with the other ro/rw flag. The lock is a folder in /dev
# (a restart clears it) with the holder's pid; a holder that was killed is
# noticed by its pid, and its BOOT mount is taken away. False after waiting
# this long.
boot_lock() {
	local n=0 pid m
	while ! mkdir "$BOOT_LOCK" 2>/dev/null; do
		pid=$(cat "$BOOT_LOCK/pid" 2>/dev/null)
		if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
			rm -rf "$BOOT_LOCK"
			continue
		fi
		n=$((n + 1))
		[ "$n" -gt $(($1 * 5)) ] && return 1
		sleep 0.2
	done
	echo $$ >"$BOOT_LOCK/pid"
	grep -o ' /mnt/andr36oid-[a-z]*-boot ' /proc/mounts 2>/dev/null | while read -r m; do
		umount "$m" 2>/dev/null
	done
	return 0
}

boot_unlock() {
	[ "$(cat "$BOOT_LOCK/pid" 2>/dev/null)" = "$$" ] && rm -rf "$BOOT_LOCK"
}

# boot_open ; mounts BOOT read-only at $BOOT_MNT (boot_rw makes it writable while
# something is written). Sets BOOT (the folder). Holds the BOOT lock until
# boot_close.
boot_open() {
	local dev
	[ -n "$BOOT" ] && return 0
	BOOT_RW=
	if ! boot_lock "$BOOT_LOCK_WAIT"; then
		log "BOOT is busy (another start-up helper)"
		return 1
	fi
	if [ -n "$BOOT_TEST" ]; then
		BOOT=$BOOT_TEST
		return 0
	fi
	mkdir -p "$BOOT_MNT"
	for dev in $BOOT_DEVS; do
		[ -e "$dev" ] || continue
		mount -t vfat -o ro,noatime "$dev" "$BOOT_MNT" 2>/dev/null || continue
		BOOT=$BOOT_MNT
		BOOT_MOUNTED=1
		return 0
	done
	boot_unlock
	return 1
}

boot_close() {
	if [ -n "$BOOT_MOUNTED" ]; then
		sync
		umount "$BOOT_MNT" 2>/dev/null
	fi
	BOOT=
	BOOT_RW=
	BOOT_MOUNTED=
	boot_unlock
}

# boot_rw ; makes the open BOOT writable (until boot_close)
boot_rw() {
	[ -n "$BOOT" ] || return 1
	[ -n "$BOOT_RW" ] && return 0
	if [ -n "$BOOT_TEST" ]; then
		[ -e "$BOOT/.readonly" ] || BOOT_RW=1
	elif mount -o remount,rw "$BOOT_MNT" 2>/dev/null; then
		BOOT_RW=1
	fi
	[ -n "$BOOT_RW" ]
}

# free_kb <folder> ; free space in KB
free_kb() {
	df -k "$1" 2>/dev/null | awk 'NR == 2 { print $4 }'
}

# trigger_file ; the make-report file on BOOT, any case, also "make-report.txt.txt"
# (Windows hides the .txt it adds) or "make_report"
trigger_file() {
	local f n
	for f in "$BOOT"/*; do
		[ -f "$f" ] || continue
		n=${f##*/}
		# no program per file: this runs while Android starts
		case $n in
		[Mm][Aa][Kk][Ee][-_][Rr][Ee][Pp][Oo][Rr][Tt] | [Mm][Aa][Kk][Ee][-_][Rr][Ee][Pp][Oo][Rr][Tt].* | [Mm][Aa][Kk][Ee]" "[Rr][Ee][Pp][Oo][Rr][Tt]*)
			echo "$f"
			return 0
			;;
		esac
	done
	return 1
}

# target [noboot] ; where the report goes: BOOT if it's open and keeps enough room
# (it is made writable only to save the zip), else EASYROMS if it's mounted,
# else internal Download
target() {
	local id state uuid free
	if [ -z "${1:-}" ] && [ -n "$BOOT" ]; then
		free=$(free_kb "$BOOT")
		case $free in
		'' | *[!0-9]*) free=0 ;;
		esac
		if [ "$free" -gt $((BOOT_KEEP_KB + 16384)) ]; then
			echo "$BOOT BOOT"
			return 0
		fi
		log "BOOT has only ${free} KB free, not saving there"
	fi
	sm list-volumes public </dev/null 2>/dev/null | while read -r id state uuid; do
		[ "$id" = "$EASYROMS_ID" ] && [ "$state" = mounted ] && [ -n "$uuid" ] &&
			[ -d "/mnt/media_rw/$uuid" ] && echo "/mnt/media_rw/$uuid EASYROMS"
	done | head -n 1 | grep . && return 0
	[ -d /data/media/0/Download ] && echo "/data/media/0/Download Download" && return 0
	return 1
}

# easyroms ; where EASYROMS is mounted, nothing if it isn't
easyroms() {
	local id state uuid
	sm list-volumes public </dev/null 2>/dev/null | while read -r id state uuid; do
		[ "$id" = "$EASYROMS_ID" ] && [ "$state" = mounted ] && [ -n "$uuid" ] &&
			[ -d "/mnt/media_rw/$uuid" ] && echo "/mnt/media_rw/$uuid"
	done | head -n 1
}

# boot_mode ; at every start: returns 1 (nothing to do) without a make-report file.
# With one: deletes it first (so a report that crashes the console isn't tried at
# every start), keeps its text as the note, then waits for the start to finish.
boot_mode() {
	local f waited=0
	# read-only just to look: other start-up helpers read BOOT at the same time
	boot_open || return 1
	if ! f=$(trigger_file); then
		boot_close
		return 1
	fi
	log "found ${f##*/} on BOOT, saving a report after the start"
	mkdir -p "$DIR"
	# its text is the description (the file may just be empty)
	tr -d '\r' <"$f" | head -c 65536 >"$DIR/note.txt"
	# the Problem report page (system) writes this file next time: root's copy would stop it
	chown system:system "$DIR/note.txt"
	chmod 0660 "$DIR/note.txt"
	if ! boot_rw || ! rm -f "$f"; then
		log "BOOT is read-only, can't delete ${f##*/}: no report (it would run at every start)"
		boot_close
		return 1
	fi
	echo "Saving a problem report, started $(date)." >"$BOOT/make-report-result.txt"
	# the start log (startlog mode) leaves this start to us
	: >"$START_PENDING"
	# not mounted while waiting: other start-up helpers use BOOT too
	boot_close
	while [ "$(getprop sys.boot_completed)" != 1 ] && [ "$waited" -lt "$BOOT_WAIT" ]; do
		sleep 5
		waited=$((waited + 5))
	done
	[ "$(getprop sys.boot_completed)" = 1 ] || log "the start didn't finish in $BOOT_WAIT s, saving what there is"
	sleep "$SETTLE"
	return 0
}

# boot_result <text> ; boot mode: one line on BOOT saying where the report went
boot_result() {
	[ "$MODE" = boot ] || return 0
	boot_open && boot_rw || return 0
	printf '%s\r\n' "$1" >"$BOOT/make-report-result.txt"
}

# hotfix_info ; the same per-start status Settings reads, plus bounded script output
hotfix_info() {
	echo "Hotfixes: paused=$(getprop persist.andr36oid.hotfix.paused), tries=$(getprop persist.andr36oid.hotfix.tries)"
	cat /data/misc/andr36oid-hotfix/status 2>/dev/null | cap 32768
	cat /data/misc/andr36oid-hotfix/log 2>/dev/null | cap 65536
}

# ktweaks_info ; the kernel command line and every Kernel Tweak that isn't the
# default (saved, this start only, or what the kernel has now), with the start
# options in kernel-tweaks.txt on BOOT ($BOOT when it's open)
ktweaks_info() {
	local key saved once now def
	echo "Kernel command line: $(cat /proc/cmdline 2>/dev/null)"
	echo "Kernel Tweaks: paused=$(getprop persist.andr36oid.kt.paused)," \
		"didn't apply=$(getprop sys.andr36oid.kt.failed)"
	echo "  start options this start: $(getprop sys.andr36oid.kt.started_with)"
	echo "  start options for the next start: $(getprop sys.andr36oid.kt.args)"
	if [ -n "$BOOT" ]; then
		if [ -e "$BOOT/kernel-tweaks.txt" ]; then
			echo "  BOOT/kernel-tweaks.txt: $(sed -n 's/^kt_args=//p' "$BOOT/kernel-tweaks.txt" | cap 4096)"
		else
			echo "  BOOT/kernel-tweaks.txt: none"
		fi
	fi
	getprop | sed -n 's/^\[sys\.andr36oid\.ktd\.\([a-z0-9_]*\)\]: .*/\1/p' | while read -r key; do
		saved=$(getprop "persist.andr36oid.kt.$key")
		once=$(getprop "sys.andr36oid.kt.$key")
		def=$(getprop "sys.andr36oid.ktd.$key")
		now=$(getprop "sys.andr36oid.ktc.$key")
		[ -n "$now" ] || now=$def
		[ -n "$saved$once" ] || [ "$now" != "$def" ] || continue
		echo "  $key: now '$now', default '$def', saved '$saved', this start only '$once'"
	done
}

# dtb_info ; the DTB boot.ini loads, and which Panels/Experimental copy on BOOT
# each top DTB is the same as (clones differ only there). BOOT must be open.
dtb_info() {
	local f h
	if [ -z "$BOOT" ]; then
		echo "BOOT: not readable"
		return 0
	fi
	echo "DTB loaded by boot.ini: $(sed -n 's/^[[:space:]]*load .* \([^ ]*\.dtb\).*/\1/p' \
		"$BOOT/boot.ini" 2>/dev/null | tr -d '\r' | tr '\n' ' ')"
	echo "DTB files on BOOT (and the Panels/Experimental copy each one is the same as):"
	find "$BOOT" -name '*.dtb' -type f 2>/dev/null | while IFS= read -r f; do
		echo "$(sha1sum <"$f" | cut -c 1-12) ${f#"$BOOT"/}"
	done >"$WORK/dtb.list"
	# shellcheck disable=SC2094 # both only read dtb.list
	while read -r h f; do
		case $f in */*) continue ;; esac
		echo "  $f sha1 $h, same as: $(grep "^$h .*/" "$WORK/dtb.list" | cut -d ' ' -f 2- |
			tr '\n' ';' | sed 's/;$//; s/;/; /g')"
	done <"$WORK/dtb.list"
	rm -f "$WORK/dtb.list"
}

# card_id <cid hex> <SD|MMC> ; hide the serial and checksum. SD puts the serial
# at digits 19-26, MMC at 21-28. Without a type, hide both possible positions.
card_id() {
	case $1 in *[!0-9a-fA-F]*) echo "(not a CID)"; return ;; esac
	case $1 in
	????????????????????????????????) ;;
	*)
		echo "(not a CID)"
		return
		;;
	esac
	case $2 in
	SD) printf '%s\n' "$1" | sed 's/^\(.\{18\}\).\{8\}\(.\{4\}\)..$/\1xxxxxxxx\2xx/' ;;
	MMC) printf '%s\n' "$1" | sed 's/^\(.\{20\}\).\{8\}\(..\)..$/\1xxxxxxxx\2xx/' ;;
	*) printf '%s\n' "$1" | sed 's/^\(.\{18\}\).\{10\}\(..\)..$/\1xxxxxxxxxx\2xx/' ;;
	esac
}

# rom_counts ; how many files are in each ROM folder on EASYROMS. Only the
# folder names from our own list are shown, never the names of games or files.
rom_counts() {
	local e name rest n other=0 top=0 d
	e=$(easyroms)
	echo "ROM folders on EASYROMS: number of files in each (no names)"
	if [ -z "$e" ]; then
		echo "EASYROMS is not mounted"
		return 0
	fi
	echo "EASYROMS: $(df -h "$e" 2>/dev/null | awk 'NR == 2 { print $2 " size, " $4 " free" }')"
	if [ -r "$ROM_FOLDERS" ]; then
		while read -r name rest; do
			case $name in '' | \#*) continue ;; esac
			[ -d "$e/$name" ] || continue
			n=$(timeout 20 find "$e/$name" -type f 2>/dev/null | wc -l)
			echo "$name: $n"
		done <"$ROM_FOLDERS"
	fi
	for d in "$e"/*; do
		if [ -f "$d" ]; then
			top=$((top + 1))
		elif [ -d "$d" ] && ! grep -q "^${d##*/}[[:space:]]" "$ROM_FOLDERS" 2>/dev/null; then
			other=$((other + 1))
		fi
	done
	echo "other folders: $other"
	echo "files at the top: $top"
}

# subsystem_file <file> : what a file in a subsystem folder is, from its first
# bytes (no name): a whole-card image, a bare file system, or something else
subsystem_file() {
	local kind
	kind=$(timeout 5 /system/bin/andr36oid-nsrun probe "$1" 2>/dev/null </dev/null)
	if [ -z "$kind" ] || [ "$kind" = unknown ]; then
		case $(timeout 5 od -An -tx1 -j510 -N2 "$1" 2>/dev/null </dev/null | tr -d ' \n') in
		55aa) kind="whole-card image" ;;
		*) kind=unknown ;;
		esac
	fi
	echo "$kind"
}

# subsystem_info ; game systems beside Android: every card's subsystem folders
# with the type, size and content of each file (no names), and the end of the
# subsystem's own logs (cleaned like every other file)
subsystem_info() {
	local m d f n ext
	echo "Subsystem folders on each card: folder, then each file's ending, size and content (no names)"
	for m in /mnt/media_rw/* /data/media/0; do
		[ -d "$m/subsystem" ] || continue
		echo "== card ${m##*/}: $(df -h "$m" 2>/dev/null | awk 'NR == 2 { print $2 " size, " $4 " free" }')"
		for d in "$m/subsystem" "$m"/subsystem/*; do
			[ -d "$d" ] || continue
			n=${d#"$m"/}
			echo "$n/"
			for f in "$d"/*; do
				[ -f "$f" ] || continue
				case ${f##*/} in
				*.img) ext=.img ;;
				*.xz | *.xz.[0-9]*) ext=.xz ;;
				*.7z | *.7z.[0-9]* | *.zip | *.gz | *.rar) ext=archive ;;
				*.meta) ext=.meta ;;
				*.part | *.partial) ext=partial ;;
				*) ext=other ;;
				esac
				echo "  $ext $(stat -c %s "$f" 2>/dev/null) bytes, $(subsystem_file "$f")"
			done
		done
	done
	echo
	for f in release.txt subsystem.log broker.log release-install.log container-import.log; do
		[ -f "/data/local/tmp/portmaster/$f" ] && [ ! -L "/data/local/tmp/portmaster/$f" ] || continue
		echo "== $f (end)"
		tail -n 200 "/data/local/tmp/portmaster/$f" 2>/dev/null
		echo
	done
	# Native ports can write arbitrary output. Bound bytes as well as lines,
	# skip links and hide guest paths and the port name before normal cleanup.
	for f in pmn.log port.log guard.log last-error last-rc session.mode; do
		[ -f "/data/local/tmp/portmaster-native/$f" ] && [ ! -L "/data/local/tmp/portmaster-native/$f" ] || continue
		echo "== portmaster-native/$f (end)"
		tail -c 65536 "/data/local/tmp/portmaster-native/$f" 2>/dev/null | tail -n 200 |
			sed -E 's#session: port=.* mode=#session: port=<hidden> mode=#; s#/roms[0-9]*/.*#/roms/<hidden>#'
		echo
	done
}

# scrub_rules ; sed -E rules that take personal things out of every file:
# Wi-Fi network names and keys, e-mail addresses (accounts), serial numbers, the
# device and host name, the last half of MAC addresses, and every path or
# document link into the user's storage (game and file names). A path is cut to
# the closing quote, or to the end of the line (names can have spaces).
scrub_rules() {
	local p
	p='(/storage/emulated/[0-9]+|/storage/self/primary|/storage/[0-9A-Fa-f-]{9,36}|/sdcard'
	p=$p'|/mnt/media_rw/[0-9A-Fa-f-]+|/data/media/[0-9]+|/mnt/user/[0-9]+/[A-Za-z0-9._-]+'
	p=$p'|/mnt/pass_through/[0-9]+/[A-Za-z0-9._-]+|/mnt/runtime/[a-z]+/[A-Za-z0-9._-]+'
	p=$p'|/mnt/installer/[0-9]+/[A-Za-z0-9._-]+|/mnt/androidwritable/[0-9]+/[A-Za-z0-9._-]+)'
	# only lines with one of these go through the rules (sed is slow on the console)
	printf '%s\n' '\#[Ss][Ss][Ii][Dd]|extra: |"-?(WPA_|NONE|SAE|OWE|WEP|IEEE|SUITE|WAPI|DPP)|[Pp][Ss][Kk]|[Pp]ass|[Ww]ep[Kk]ey|Account|@|[Ss]erial|hostname|device_name|bluetooth_|[0-9A-Fa-f]{2}:[0-9A-Fa-f]{2}:[0-9A-Fa-f]{2}:|content:|primary|/storage/|/sdcard|/mnt/|/data/media/|^\[#{'
	cat <<'EOF'
s/([Ss][Ss][Ii][Dd][^"'<>]{0,12})"[^"]*"/\1"<ssid>"/g
s/([Ss][Ss][Ii][Dd][^"'<>]{0,12})'[^']*'/\1'<ssid>'/g
s/(extra: )"[^"]*"/\1"<ssid>"/g
s/"[^"]*"-?(WPA_PSK|WPA_EAP|IEEE8021X|NONE|SAE|OWE|WEP|SUITE_B_192|WAPI_PSK|WAPI_CERT|DPP)/"<ssid>"\1/g
s/([Pp][Ss][Kk]|[Pp]ass[Ww]ord|[Pp]assphrase|[Pp]re[Ss]hared[Kk]ey|[Ww]ep[Kk]ey[s0-9]*)(["']?[[:space:]]*[:=][[:space:]]*)[^[:space:],;)}]+/\1\2<hidden>/g
s/(Account[[:space:]]*\{name=)[^,}]*/\1<hidden>/g
s/[A-Za-z0-9._%+-]+@[A-Za-z0-9-]*[A-Za-z][A-Za-z0-9-]*(\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}/<email>/g
s/([Ss])erial_(console|debugger)/\1er1al_\2/g
s/^(\[[^]]*([Ss]erial|hostname|device_name|bt\.name|ssid)[^]]*\]: \[).*\]$/\1<hidden>]/
s/^(device_name|bluetooth_name|bluetooth_address|[a-z_]*ssid[a-z_]*)=.*/\1=<hidden>/
s/([Ss]erial[A-Za-z_]*[[:space:]]*[=:][[:space:]]*)[^[:space:],;)}]+/\1<hidden>/g
s/([Ss])er1al_(console|debugger)/\1erial_\2/g
s/(([0-9A-Fa-f]{2}:){3})[0-9A-Fa-f]{2}:[0-9A-Fa-f]{2}:[0-9A-Fa-f]{2}/\1xx:xx:xx/g
s#(content://[A-Za-z0-9._-]+)/[^[:space:]"']*#\1/<hidden>#g
s#(primary(%3A|:))[^[:space:]"'&]+#\1<hidden>#g
EOF
	printf 's#"%s/[^"]*"#"\\1/<hidden>"#g\n' "$p"
	printf 's#'\''%s/[^'\'']*'\''#'\''\\1/<hidden>'\''#g\n' "$p"
	printf 's#%s/[^<].*$#\\1/<hidden>#\n' "$p"
	echo '}'
}

# readme ; README.txt in the zip: what is in the report and what is left out
readme() {
	cat <<'EOF'
andr36oid problem report
========================

Saved by Settings > System > Problem report, or at the start of the console
because a file make-report.txt was on the BOOT drive. Please send the whole
.zip file with your bug report.

What is in it
-------------
summary.txt   version, build, kernel, battery, which console and DTB (device
              tree model, the DTB boot.ini loads and which Panels/Experimental
              copy it matches), and what you typed
system.txt    system properties, kernel command line, CPU, memory, mounts,
              free space, running processes, interrupts, kernel modules
logcat.txt    the Android log since the start (all buffers)
logcat-previous-start.txt  the Android log of the start before, if kept
kernel.txt    the kernel log (dmesg)
previous-start-*.txt  the kernel log and crash record of the start before,
              if the console restarted (pstore/ramoops)
crashes.txt   crash reports (tombstones, ANRs): the list and the newest few,
              and Android's crash records (dropbox)
power.txt     battery and charger (power_supply), sleep, temperatures
              (thermal zones), CPU, GPU and memory speeds,
              dumpsys battery/power/alarm
devices.txt   USB devices, input devices (buttons, sticks) and their events,
              the last Find an unknown button scans (pin levels, ADC inputs),
              the SD cards (maker, name, date, ID without the serial number),
              the built-in eMMC's partitions if Kernel Tweaks switched it on,
              network addresses, dumpsys input/usb/ethernet/audio/display,
              storage volumes
apps.txt      installed apps and versions, open screens, memory use, Magisk
              modules, system settings (global, system), the first start's setup log
roms.txt      how many files are in each ROM folder on EASYROMS
subsystem.txt the game systems' folders on each card (type and size of each
              file, no names), install logs, broker and native port logs
start-log-*   the logs of a start that didn't finish, if one was saved
              while BOOT couldn't be written
emmc-boot/    andr36oid installed on the built-in eMMC: the start logs and
              newest report its own starts saved on the eMMC's BOOT

What is left out or blanked
---------------------------
- Wi-Fi network names and passwords; the Wi-Fi and Bluetooth dumps
- accounts and e-mail addresses
- contacts, messages, photos: nothing is read from them
- the names of your games and files: every path into your storage is cut
  to "<hidden>"; roms.txt has only numbers
- serial numbers of the console, the SD card and USB devices, the device
  name, the second half of every MAC address

The logs can still mention the names of Bluetooth devices or apps you used.
Have a look before you post it in public.
EOF
}

# ---- start log (startlog mode): for a start that never finishes ----

# startlog_readme ; README.txt in a start log zip
startlog_readme() {
	cat <<'EOT'
andr36oid start log
===================

Saved because Android did not finish starting (the boot logo stayed on the
screen). Please attach this .zip file to your bug report, and say which
console you have and what the screen shows.

summary.txt   version, kernel, battery, how long the start waited, which
              console and DTB (device tree, the DTB boot.ini loads and which
              Panels/Experimental copy it matches)
system.txt    system properties (which services run or keep restarting),
              kernel command line, memory, mounts, free space, processes
logcat.txt    the Android log of this start (main, system, crash)
logcat-previous-start.txt  the Android log of the start before, if kept
kernel.txt    the kernel log (dmesg)
previous-start-*.txt  the kernel log and crash record of the start before,
              if the console restarted (pstore, last_kmsg)
crashes.txt   the list of crash reports (tombstones, ANRs) and the newest
              two tombstones

Wi-Fi names and keys, e-mail addresses, serial numbers and the names of your
games and files are taken out, like in the problem report.
EOT
}

# emmc_boot_logs <folder> ; from an SD start: the start logs and the newest report
# that andr36oid installed on the built-in eMMC saved on its own BOOT (its starts
# can't reach the SD card's). Read-only, the eMMC is read-only on SD starts anyway.
emmc_boot_logs() {
	local m=$DIR/emmc-boot-mnt f
	[ -e "$EMMC_BOOT_DEV" ] || return 0
	# started from the eMMC: that BOOT is this start's own
	[ "$(readlink -f "$EMMC_BOOT_DEV")" = "$(readlink -f /dev/block/by-name/BOOT 2>/dev/null)" ] && return 0
	mkdir -p "$m" || return 0
	if ! mount -t vfat -o ro,noatime "$EMMC_BOOT_DEV" "$m" 2>/dev/null; then
		rmdir "$m"
		return 0
	fi
	mkdir -p "$1/emmc-boot"
	# shellcheck disable=SC2012 # names carry the date, sorted by name
	for f in $(ls "$m"/andr36oid-reports/start-log-* 2>/dev/null | sort | tail -n 2) \
		$(ls "$m"/andr36oid-reports/report-*.zip 2>/dev/null | sort | tail -n 1) \
		"$m"/andr36oid-start-log.txt "$m"/make-report-result.txt "$m"/kernel-tweaks.txt; do
		[ -f "$f" ] && cp "$f" "$1/emmc-boot/"
	done
	ls -la "$m" "$m"/andr36oid-reports >"$1/emmc-boot/files.txt" 2>&1
	umount "$m"
	rmdir "$m"
	log "built-in eMMC BOOT: $(ls "$1/emmc-boot" | wc -l) files"
}

# startlog_collect <minutes> <first start: yes|no> ; the logs of this start into
# $WORK. Only what works while Android hangs: nothing that asks system_server
# (dumpsys, sm, pm, settings would wait for it).
startlog_collect() {
	local f
	{
		echo "andr36oid start log"
		echo "Android did not finish starting in $1 minutes (first start of this card: $2)."
		echo "Saved:   $(date)"
		echo "Version: $(getprop ro.andr36oid.version)"
		echo "Build:   $(getprop ro.build.fingerprint)"
		echo "Starts:  $(getprop persist.andr36oid.boot_count) completed"
		echo "Device:  $(getprop ro.product.device) ($(getprop ro.boot.hardware))"
		echo "Kernel:  $(uname -a)"
		echo "Up:      $(uptime)"
		echo "Boot reason: $(getprop sys.boot.reason) (last: $(getprop ro.boot.bootreason))"
		echo "Boot animation: $(getprop init.svc.bootanim), zygote: $(getprop init.svc.zygote)," \
			"system_server restarts: $(getprop sys.system_server.start_count)"
		echo "Battery: $(read_value /sys/class/power_supply/battery/capacity 2>/dev/null)%," \
			"$(read_value /sys/class/power_supply/battery/status 2>/dev/null)," \
			"$(read_value /sys/class/power_supply/battery/voltage_now 2>/dev/null) uV"
		echo
		echo "Device tree model: $(tr -d '\0' </proc/device-tree/model 2>/dev/null)"
		echo "Device tree compatible: $(tr '\0' ' ' </proc/device-tree/compatible 2>/dev/null)"
		echo "Board revision (U-Boot hwrev): $(getprop ro.boot.revision)"
		if boot_open; then
			dtb_info
			echo
			ktweaks_info
			hotfix_info
			boot_close
		else
			echo "BOOT: not readable"
			ktweaks_info
			hotfix_info
		fi
		echo
	} >"$WORK/summary.txt"
	run system.txt 10 getprop
	run system.txt 5 cat /proc/cmdline
	run system.txt 5 cat /proc/meminfo
	run system.txt 5 cat /proc/mounts
	run system.txt 10 df -h
	run system.txt 10 ps -A -o USER,PID,PPID,VSZ,RSS,PCY,S,WCHAN,TIME,NAME
	run logcat.txt 60 logcat -d -b main,system,crash -v threadtime
	run logcat-previous-start.txt 30 logcat -L -b main,system,crash -v threadtime
	run kernel.txt 10 dmesg
	for f in /sys/fs/pstore/* /proc/last_kmsg; do
		[ -f "$f" ] || continue
		cap 2097152 <"$f" >"$WORK/previous-start-${f##*/}.txt"
	done
	run crashes.txt 5 ls -la /data/tombstones /data/anr
	# shellcheck disable=SC2010,SC2012 # newest first needs ls -t; names are tombstone_NN
	for f in $(ls -t /data/tombstones/tombstone_* 2>/dev/null | grep -v '\.pb$' | head -n 2); do
		show crashes.txt "$f"
	done
	# the same cleaning as the problem report
	scrub_rules >"$START_WORK/scrub.sed"
	for f in "$WORK"/*; do
		[ -f "$f" ] || continue
		if sed -E -f "$START_WORK/scrub.sed" "$f" >"$f.s"; then
			mv -f "$f.s" "$f"
		else
			rm -f "$f" "$f.s"
			log "couldn't clean ${f##*/}, left out"
		fi
	done
	startlog_readme >"$WORK/README.txt"
}

# startlog_note <file> ; the note at the top of BOOT: what happened and where the
# logs are. In three languages: the console's language isn't known this early.
startlog_note() {
	local f
	# UTF-8 with a BOM, so old Notepad shows the accents
	printf '\357\273\277'
	{
		echo "Android did not finish starting on this console ($(date))."
		echo "Its logs were saved in the folder andr36oid-reports on this drive."
		echo "Please attach the newest start-log file to an issue at"
		echo "https://github.com/andr36oid/releases/issues and say which console you have."
		echo
		echo "Android no terminó de arrancar en esta consola."
		echo "Sus registros se guardaron en la carpeta andr36oid-reports de esta unidad."
		echo "Adjunta el archivo start-log más nuevo a un reporte (issue) en"
		echo "https://github.com/andr36oid/releases/issues y di qué consola tienes."
		echo
		echo "O Android não terminou de iniciar neste console."
		echo "Os registros foram salvos na pasta andr36oid-reports desta unidade."
		echo "Anexe o arquivo start-log mais recente a uma issue em"
		echo "https://github.com/andr36oid/releases/issues e diga qual console você tem."
		echo
		echo "Newest / Más nuevo / Mais novo: andr36oid-reports/$1"
		echo "Kept / Guardados / Guardados:"
		for f in "$BOOT/andr36oid-reports"/start-log-*; do
			[ -f "$f" ] && echo "  ${f##*/}"
		done
	} | sed 's/$/\r/'
}

# prune_start_logs <folder> <keep> ; keeps the file just saved and the newest others
# by name (the date in it), like the reports
prune_start_logs() {
	local f
	for f in "$1"/start-log-*; do
		case $f in *.tmp) continue ;; esac
		[ -f "$f" ] && [ "${f##*/}" != "$FILE" ] && echo "$f"
	done | sort -r | tail -n +"$2" | while IFS= read -r f; do rm -f "$f"; done
}

# prune_tmp <folder> ; a copy cut off by a power cut stays behind as a .tmp. Both
# locks are held here and nothing else writes these names, so any left is stale.
prune_tmp() {
	local f
	for f in "$1"/start-log-*.tmp "$1"/report-*.tmp; do
		[ -f "$f" ] && rm -f "$f"
	done
	return 0
}

# startlog_save ; copies $ZIP to BOOT (read-write only for the copy), else keeps it
# in /data (BOOT missing, busy, full or read-only), where the next problem report
# takes it along
startlog_save() {
	local free kb
	kb=$(($(wc -c <"$ZIP") / 1024 + 1))
	if boot_open; then
		free=$(free_kb "$BOOT")
		case $free in
		'' | *[!0-9]*) free=0 ;;
		esac
		if [ "$free" -le $((BOOT_KEEP_KB + 16384 + kb)) ]; then
			log "BOOT has only ${free} KB free, not saving the start log there"
		elif boot_rw && mkdir -p "$BOOT/andr36oid-reports" &&
			prune_tmp "$BOOT/andr36oid-reports" &&
			cp "$ZIP" "$BOOT/andr36oid-reports/$FILE.tmp" &&
			mv -f "$BOOT/andr36oid-reports/$FILE.tmp" "$BOOT/andr36oid-reports/$FILE"; then
			prune_start_logs "$BOOT/andr36oid-reports" "$START_KEEP"
			startlog_note "$FILE" >"$BOOT/andr36oid-start-log.txt"
			sync
			boot_close
			log "start log saved on BOOT: andr36oid-reports/$FILE ($kb KB)"
			return 0
		else
			rm -f "$BOOT/andr36oid-reports/$FILE.tmp" 2>/dev/null
			log "BOOT can't be written, keeping the start log in $START_KEPT"
		fi
		boot_close
	else
		log "BOOT can't be opened, keeping the start log in $START_KEPT"
	fi
	mkdir -p "$START_KEPT" && cp "$ZIP" "$START_KEPT/$FILE" || return 1
	prune_start_logs "$START_KEPT" "$START_KEEP"
	log "start log kept in $START_KEPT/$FILE"
}

startlog_finish() {
	boot_close
	rm -rf "$START_WORK"
	rmdir "$LOCK" 2>/dev/null
}

# startlog_mode ; at every start. Sleeps while the start runs (a few getprop calls)
# and ends when it is done: that is all on a normal start. Only when Android hasn't
# finished after START_WAIT (START_WAIT_FIRST on the first start of a card or of a
# new version) it saves one start log. It runs once per start, and BOOT keeps the newest 3.
startlog_mode() {
	local limit=$START_WAIT first=no waited=0 tries=0 f build
	build=$(getprop ro.build.fingerprint)
	# the first start of this /data: PackageManager writes packages.xml during it
	# (the same test as the first-start boot animation)
	if [ ! -e /data/system/packages.xml ] && [ ! -e /data/system/packages-backup.xml ]; then
		limit=$START_WAIT_FIRST
		first=yes
	elif [ "$(cat "$START_BUILD" 2>/dev/null)" != "$build" ]; then
		# the first start of a new version (the updater keeps /data): Android
		# optimizes every app again, which can take minutes on this chip
		limit=$START_WAIT_FIRST
		first="no, first start of a new version"
	fi
	while [ "$(getprop sys.andr36oid.boot_success)" != 1 ]; do
		[ "$waited" -ge "$limit" ] && break
		sleep "$START_STEP"
		waited=$((waited + START_STEP))
	done
	if [ "$(getprop sys.andr36oid.boot_success)" = 1 ]; then
		[ "$first" = no ] || echo "$build" >"$START_BUILD"
		return 0
	fi
	if [ -e "$START_PENDING" ]; then
		log "the start didn't finish, but make-report.txt saves a full report"
		return 0
	fi
	log "the start didn't finish in $((limit / 60)) minutes, saving a start log"
	# one at a time with the reports
	while ! mkdir "$LOCK" 2>/dev/null; do
		[ "$tries" -ge 12 ] && { log "a report is being saved, no start log"; return 0; }
		sleep 5
		tries=$((tries + 1))
	done
	trap startlog_finish EXIT
	trap 'exit 143' TERM INT
	NAME=start-log-$(date +%Y%m%d-%H%M%S)
	WORK=$START_WORK/$NAME
	rm -rf "$START_WORK"
	mkdir -p "$WORK" || return 1
	startlog_collect $((limit / 60)) "$first"
	if command -v zip >/dev/null 2>&1; then
		FILE=$NAME.zip
		ZIP=$START_WORK/$FILE
		(cd "$START_WORK" && zip -q -r -X "$ZIP" "$NAME") || { log "packing the start log failed"; return 1; }
	else
		# no zip: the files one after the other in one text file
		FILE=$NAME.txt
		ZIP=$START_WORK/$FILE
		for f in "$WORK"/*; do
			echo "======== ${f##*/}"
			cat "$f"
		done >"$ZIP"
	fi
	startlog_save
}

boottiming_finish() {
	boot_close
	if [ -e "$TIMING_WORK/done" ]; then
		rm -f "$TIMING_WORK/props.tmp" "$TIMING_WORK/kernel.tmp" \
			"$TIMING_WORK/report.tmp" "$TIMING_WORK/clean.tmp" "$TIMING_WORK/scrub.tmp"
	else
		rm -rf "$TIMING_WORK"
	fi
}

record_boot_budget() {
	local id=$1 mode=$2 observed=$3 history tmp row duration baseline slow
	history=$DIR/boot-history
	case $id in '' | *[!0-9a-f-]*) return 1 ;; esac
	[ "${#id}" -eq 36 ] || return 1
	[ "$mode" = android ] || [ "$mode" = linux ] || return 1
	duration=$(echo "$observed" | awk '$1 ~ /^[0-9]+\.[0-9]+$/ { printf "%.0f", $1 * 1000 }')
	[ -n "$duration" ] || return 1
	if [ -f "$history" ] && grep -q "^$id " "$history"; then
		return 0
	fi
	baseline=$(awk -v mode="$mode" '$2 == mode && $3 ~ /^[0-9]+$/ { print $3 }' \
		"$history" 2>/dev/null | tail -n 5 | sort -n | awk '
		{ samples[NR]=$1 }
		END {
			if (NR < 3) print 0
			else if (NR % 2) print samples[int(NR / 2) + 1]
			else printf "%.0f\n", (samples[NR / 2] + samples[NR / 2 + 1]) / 2
		}')
	slow=0
	if [ "$baseline" -gt 0 ] && [ "$duration" -ge $((baseline + 5000)) ] \
		&& [ "$((duration * 2))" -ge "$((baseline * 3))" ]; then
		slow=1
	fi
	row="$id $mode $duration $baseline $slow"
	tmp=$(mktemp "$DIR/boot-history.XXXXXX") || return 1
	if { [ ! -f "$history" ] || tail -n 19 "$history"; } >"$tmp" \
		&& echo "$row" >>"$tmp" && chmod 0644 "$tmp" && mv -f "$tmp" "$history"; then
		[ "$slow" -eq 0 ] || log "slow $mode startup: ${duration} ms (recent median ${baseline} ms)"
		return 0
	fi
	rm -f "$tmp"
	return 1
}

# No polling and no framework calls. Observe the completion trigger before any
# contention on BOOT. A successful atomic replacement keeps just the latest boot;
# failures leave the previous report intact and may be retried with ctl.start.
boottiming_mode() {
	local observed completed pid free kb out id mode snapshot launch_ns
	observed=$(cat /proc/uptime 2>/dev/null)
	completed=$(getprop sys.boot_completed)
	[ "$(getprop sys.andr36oid.boot_success)" = 1 ] || return 0
	[ ! -e "$TIMING_WORK/done" ] || return 0
	if ! mkdir "$TIMING_WORK" 2>/dev/null; then
		pid=$(cat "$TIMING_WORK/pid" 2>/dev/null)
		# Reclaim only a dead writer, never another running snapshot.
		[ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null || return 0
		rm -rf "$TIMING_WORK"
		mkdir "$TIMING_WORK" 2>/dev/null || return 0
	fi
	echo $$ >"$TIMING_WORK/pid"
	trap boottiming_finish EXIT
	trap 'exit 0' TERM INT
	id=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
	mode=android
	[ "$completed" = 1 ] || mode=linux
	# Init's first service-start time stays fixed even if the snapshot is retried
	# an hour later after another boot_completed event.
	launch_ns=$(getprop ro.boottime.andr36oid-boottiming)
	case $launch_ns in
		'' | *[!0-9]*) ;;
		*) observed=$(awk -v ns="$launch_ns" 'BEGIN { printf "%.3f", ns / 1e9 }') ;;
	esac
	record_boot_budget "$id" "$mode" "$observed" || log "boot budget could not be saved"
	timeout 5 getprop >"$TIMING_WORK/props.tmp" || return 1
	# Keep original kernel timestamps; no dmesg -T wall-clock conversion. Bound
	# both the read time and storage even on a noisy kernel. Errors stay visible.
	timeout 10 dmesg 2>&1 | tail -c 2097152 >"$TIMING_WORK/kernel.tmp"
	# The snapshot is taken; the rest (seconds of text filtering and a BOOT mount) waits until
	# the home screen is up and the start's other work is done.
	[ "$mode" != android ] || sleep "$TIMING_SETTLE"
	{
		echo "andr36oid boot timing"
		echo "Saved: $(date -u)"
		echo "Kernel boot ID: $id"
		echo "sys.boot_completed=$completed"
		echo "sys.andr36oid.boot_success=$(getprop sys.andr36oid.boot_success)"
		echo "direct guest first frame=$(getprop sys.andr36oid.subsystem.direct_frame)"
		echo "Completion observed at reporter startup (seconds since boot): $observed"
		echo "Reporter first start CLOCK_BOOTTIME ns: $launch_ns"
		echo "Observation follows init trigger dispatch/scheduling; it is an upper bound, not the exact property-set time."
		echo
		echo "== All ro.boottime.*: raw value, property (numeric ascending)"
		echo "Mixed units: service starts and init start/stages are ns; cold_boot_wait and mount_all.* are ms durations."
		sed -n 's/^\[\(ro\.boottime\.[^]]*\)\]: \[\([^]]*\)\]$/\2 \1/p' \
			"$TIMING_WORK/props.tmp" | sort -n
		echo
		echo "== Service first starts: seconds since boot, gap from previous start, property"
		echo "Gaps show launch spacing, NOT service runtime/readiness or proven dependencies."
		sed -n 's/^\[\(ro\.boottime\.[^]]*\)\]: \[\([0-9][0-9]*\)\]$/\2 \1/p' \
			"$TIMING_WORK/props.tmp" | sort -n | awk '
			$2 !~ /^ro\.boottime\.init($|\.)/ {
				t = $1 / 1000000000
				if (seen) printf "%.6f %.6f %s\n", t, t - prev, $2
				else printf "%.6f - %s\n", t, $2
				prev = t; seen = 1
			}'
		echo
		echo "== getprop ro.boottime.init* (prefix from the snapshot; getprop takes no glob)"
		sed -n '/^\[ro\.boottime\.init[^]]*\]:/p' "$TIMING_WORK/props.tmp"
		echo
		echo "== Top 20 slow init commands: duration ms, original timestamped kernel line"
		awk '/init:.*Command .* took [0-9]+ms/ {
			for (i = 1; i < NF; i++) if ($i == "took" && $(i+1) ~ /^[0-9]+ms$/) {
				n = $(i+1); sub(/ms$/, "", n); print n, $0; break
			}
		}' "$TIMING_WORK/kernel.tmp" | sort -rn | head -n 20
		echo
		echo "== Init/storage milestones (last 300 matching kernel lines)"
		grep -E 'init:|ueventd:|fs_mgr|andr36oid-' "$TIMING_WORK/kernel.tmp" | tail -n 300
		echo
		echo "== Kernel tail (last 1200 lines of at most 2 MiB)"
		echo "An empty milestone list can mean printk filtering, ring-buffer wrap, or denied dmesg."
		tail -n 1200 "$TIMING_WORK/kernel.tmp"
	} >"$TIMING_WORK/report.tmp" || return 1
	# Use the same privacy filter as problem reports, retaining timing columns.
	scrub_rules >"$TIMING_WORK/scrub.tmp"
	sed -E -f "$TIMING_WORK/scrub.tmp" "$TIMING_WORK/report.tmp" >"$TIMING_WORK/clean.tmp" || return 1
	if snapshot=$(mktemp "$DIR/boot-timing.XXXXXX"); then
		if ! cat "$TIMING_WORK/clean.tmp" >"$snapshot" || ! chmod 0644 "$snapshot" \
			|| ! mv -f "$snapshot" "$DIR/boot-timing.txt"; then
			rm -f "$snapshot"
		fi
	fi
	if ! boot_open; then
		log "boot timing: BOOT unavailable/busy, previous report kept"
		return 1
	fi
	free=$(free_kb "$BOOT")
	case $free in '' | *[!0-9]*) free=0 ;; esac
	kb=$(($(wc -c <"$TIMING_WORK/clean.tmp") / 1024 + 1))
	if [ "$free" -le $((BOOT_KEEP_KB + kb)) ] || ! boot_rw; then
		log "boot timing: BOOT full/read-only, previous report kept"
		return 1
	fi
	out=$BOOT/andr36oid-reports/boot-timing.txt
	mkdir -p "$BOOT/andr36oid-reports" || return 1
	if ! {
		cat "$TIMING_WORK/clean.tmp"
		echo
		echo "== /proc/uptime at BOOT write time (seconds, idle seconds)"
		cat /proc/uptime
	} >"$out.tmp" || ! mv -f "$out.tmp" "$out"; then
		rm -f "$out.tmp"
		log "boot timing: BOOT write failed, previous report kept"
		return 1
	fi
	boot_close
	: >"$TIMING_WORK/done"
	log "boot timing saved on BOOT: andr36oid-reports/boot-timing.txt"
	return 0
}

finish() {
	boot_close
	rmdir "$LOCK" 2>/dev/null
}

if [ "$MODE" = boottiming ]; then
	# Diagnostic failure must not propagate as a boot failure.
	boottiming_mode
	exit 0
fi
if [ "$MODE" = startlog ]; then
	startlog_mode
	exit $?
fi
if [ "$MODE" = boot ]; then
	boot_mode || exit 0
fi

EASYROMS_ID=$(getprop sys.andr36oid.easyroms.id 2>/dev/null)
if [ -z "$EASYROMS_ID" ] && [ "$(getprop sys.andr36oid.easyroms.ready 2>/dev/null)" != 1 ]; then
	EASYROMS_ID="public:179,7"
fi

# one report at a time (the page and a start-up report); the lock is in /dev, so a
# restart clears it
tries=0
while ! mkdir "$LOCK" 2>/dev/null; do
	if [ "$MODE" != boot ] || [ "$tries" -ge 60 ]; then
		log "another report is being saved"
		# the page shows why nothing happens
		[ "$MODE" != boot ] && status "error busy"
		exit 1
	fi
	sleep 5
	tries=$((tries + 1))
done
trap finish EXIT

rm -rf "$DIR"/report-*
mkdir -p "$WORK" || { status "error cant_write"; exit 1; }

# read-only while the report is made; BOOT is only written to save it
boot_open || log "BOOT not found"
if ! T=$(target); then
	status "error no_storage"
	boot_result "No problem report: no room on BOOT, EASYROMS or internal storage."
	rm -rf "$WORK"
	exit 1
fi
ROOT=${T% *}
SHOWN=${T##* }

step 1 system
{
	echo "andr36oid problem report"
	echo "Saved:   $(date)"
	echo "Version: $(getprop ro.andr36oid.version)"
	echo "Build:   $(getprop ro.build.fingerprint)"
	echo "Starts:  $(getprop persist.andr36oid.boot_count) completed"
	echo "Device:  $(getprop ro.product.device) ($(getprop ro.boot.hardware))"
	echo "Kernel:  $(uname -a)"
	echo "Up:      $(uptime)"
	echo "Boot reason: $(getprop sys.boot.reason) (last: $(getprop sys.boot.reason.last))"
	# shellcheck disable=SC2012 # plain sysfs names, sorted like ls
	echo "Previous start's logs: $(ls /sys/fs/pstore 2>/dev/null | tr '\n' ' ')"
	echo "Battery: $(read_value /sys/class/power_supply/battery/capacity 2>/dev/null)%," \
		"$(read_value /sys/class/power_supply/battery/status 2>/dev/null)," \
		"$(read_value /sys/class/power_supply/battery/voltage_now 2>/dev/null) uV"
	echo
	if [ -n "$ERRDETECT" ]; then
		# made without the user: note.txt is from some earlier report
		echo "What went wrong (an error andr36oid found, the report was made by itself):"
		printf '%s\n' "$ERRDETECT"
	else
		echo "What went wrong (typed by the user):"
		if [ -s "$DIR/note.txt" ]; then cap 65536 <"$DIR/note.txt"; else echo "(nothing typed)"; fi
	fi
	echo
} >"$WORK/summary.txt"
# Which console and which DTB: clones differ only there
{
	echo "Started by: $MODE"
	echo "Device tree model: $(tr -d '\0' </proc/device-tree/model 2>/dev/null)"
	echo "Device tree compatible: $(tr '\0' ' ' </proc/device-tree/compatible 2>/dev/null)"
	echo "Board revision (U-Boot hwrev): $(getprop ro.boot.revision)"
	dtb_info
	echo
	ktweaks_info
	hotfix_info
	echo
} >>"$WORK/summary.txt"
# not mounted while the rest is collected (minutes): other helpers use BOOT too
boot_close
run system.txt 10 getprop
run system.txt 5 cat /proc/cmdline
run system.txt 5 cat /proc/cpuinfo
run system.txt 5 cat /proc/meminfo
# Capture RAM and compressed swap before the heavier dumpsys/log collection.
# mm_stat reports original bytes, compressed bytes and physical pool bytes;
# disksize/SwapTotal are logical capacity, not allocated physical RAM.
show memory.txt /proc/uptime /proc/meminfo /proc/swaps /proc/pressure/memory \
	/proc/vmstat /proc/sys/vm/swappiness /proc/sys/vm/page-cluster \
	/proc/sys/vm/min_free_kbytes /proc/sys/vm/extra_free_kbytes \
	/proc/sys/vm/watermark_scale_factor /sys/module/zswap/parameters/enabled
show memory.txt /sys/block/zram*/disksize /sys/block/zram*/comp_algorithm \
	/sys/block/zram*/mm_stat /sys/block/zram*/io_stat /sys/block/zram*/bd_stat \
	/sys/block/zram*/mem_limit /sys/block/zram*/debug_stat
run system.txt 5 cat /proc/mounts
run system.txt 10 df -h
run system.txt 10 ps -A -o USER,PID,PPID,VSZ,RSS,PCY,S,WCHAN,TIME,NAME
# Tasks waiting on disk or a lock (state D) and where in the kernel they wait: a hang
# with an idle CPU shows up here
run system.txt 10 sh -c 'for d in /proc/[0-9]*; do
	grep -q "^State:.*D" "$d/status" 2>/dev/null || continue
	echo "== ${d#/proc/} $(cat "$d/comm" 2>/dev/null)"
	cat "$d/stack" 2>/dev/null
	for t in "$d"/task/[0-9]*; do
		[ "$t" = "$d/task/${d#/proc/}" ] && continue
		grep -q "^State:.*D" "$t/status" 2>/dev/null || continue
		echo "-- thread ${t##*/} $(cat "$t/comm" 2>/dev/null)"
		cat "$t/stack" 2>/dev/null
	done
done'
run system.txt 15 top -b -n 1 -m 30
run system.txt 5 cat /proc/interrupts
run system.txt 5 cat /sys/kernel/debug/gpio
run system.txt 5 cat /proc/zoneinfo
run system.txt 5 lsmod

step 2 logcat
run logcat.txt 60 logcat -d -b all -v threadtime
# the previous start's Android log, kept in RAM across a restart (debuggable builds)
run logcat-previous-start.txt 30 logcat -L -b all -v threadtime

step 3 kernel
run kernel.txt 10 dmesg
show boot-timing.txt "$DIR/boot-history" "$DIR/boot-timing.txt"
# the previous start's kernel log and crash records, kept in RAM across a restart
for f in /sys/fs/pstore/*; do
	[ -f "$f" ] || continue
	cap 2097152 <"$f" >"$WORK/previous-start-${f##*/}.txt"
done

step 4 crashes
run crashes.txt 5 ls -la /data/tombstones /data/anr
# shellcheck disable=SC2010,SC2012 # newest first needs ls -t; names are tombstone_NN and anr_*
for f in $(ls -t /data/tombstones/tombstone_* 2>/dev/null | grep -v '\.pb$' | head -n 3) \
	$(ls -t /data/anr/* 2>/dev/null | head -n 2); do
	show crashes.txt "$f"
done
run crashes.txt 20 dumpsys dropbox
# one tag per call: dumpsys dropbox only shows entries that match every argument
for tag in system_server_crash system_server_watchdog system_server_anr \
	system_server_native_crash system_app_crash system_app_anr data_app_crash \
	data_app_anr SYSTEM_TOMBSTONE SYSTEM_RESTART SYSTEM_LAST_KMSG; do
	run crashes.txt 20 dumpsys dropbox --print "$tag"
done

step 5 power
show power.txt /sys/power/state /sys/power/mem_sleep /sys/power/wakeup_count \
	/sys/power/wake_lock /sys/power/suspend_stats/* /sys/kernel/wakeup_reasons/* \
	/sys/module/rockchip_pm_config/parameters/*
show power.txt /sys/class/power_supply/*/uevent
# fuel gauge: how the level was picked at boot, capacity and charge limit knobs
B=/sys/class/power_supply/battery/device
show power.txt $B/gauge_boot $B/design_capacity_mah $B/charge_limit_percent \
	$B/charge_limit_active
# charging speed setting (night/o2-kernel-charge-speed); current_now in the battery
# uevent is the real charge current, ac or usb online says which charger type
show power.txt /sys/class/power_supply/ac/device/charge_current_ma \
	/sys/class/power_supply/ac/device/charge_current_default_ma
# charging diagnostics (Battery details > Charging diagnostics): what the PMIC and
# the detect pin see, plug interrupt counts, charger registers; then the plug
# interrupt lines, the PMIC's and the USB PHY's (bvalid = 5 V on the USB port)
show power.txt /sys/class/power_supply/ac/device/andr36oid_diag
run power.txt 5 grep -iE 'rk817|plug|dc_det|bvalid|otg|usb2phy|linestate' /proc/interrupts
for z in /sys/class/thermal/thermal_zone*; do
	echo "$z $(read_value "$z/type" 2>/dev/null) $(read_value "$z/temp" 2>/dev/null)" >>"$WORK/power.txt"
done
show power.txt /sys/devices/system/cpu/cpu0/cpufreq/scaling_* \
	/sys/devices/system/cpu/cpu0/cpufreq/stats/time_in_state \
	/sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_*_freq
# GPU and memory speeds (devfreq), with the overclock speeds when one was turned on
show power.txt /sys/class/devfreq/*/governor /sys/class/devfreq/*/cur_freq \
	/sys/class/devfreq/*/min_freq /sys/class/devfreq/*/max_freq \
	/sys/class/devfreq/*/available_frequencies /sys/class/devfreq/*/overclock_frequencies \
	/sys/class/devfreq/*/trans_stat
# idle states per core: Deep sleep page's switches (disable) and how often each was used
for c in /sys/devices/system/cpu/cpu[0-9]*/cpuidle/state*; do
	echo "$c $(read_value "$c/name" 2>/dev/null) disable=$(read_value "$c/disable" 2>/dev/null)" \
		"usage=$(read_value "$c/usage" 2>/dev/null) time=$(read_value "$c/time" 2>/dev/null)" >>"$WORK/power.txt"
done
# status LED (Settings > Display > Status light): colour table, settings, what it shows
L=/sys/devices/platform/andr36oid-status-led
show power.txt $L/table $L/mode $L/battery $L/charging $L/full $L/notify $L/state
run power.txt 20 dumpsys battery
run power.txt 20 dumpsys power
run power.txt 20 dumpsys suspend_control_internal
run power.txt 20 dumpsys alarm

step 6 devices
run devices.txt 10 lsusb
for d in /sys/bus/usb/devices/*; do
	[ -r "$d/idVendor" ] || continue
	echo "$d $(read_value "$d/idVendor"):$(read_value "$d/idProduct") $(read_value "$d/manufacturer" 2>/dev/null)" \
		"$(read_value "$d/product" 2>/dev/null) speed $(read_value "$d/speed" 2>/dev/null)" >>"$WORK/devices.txt"
done
# what Settings > USB devices said the last time it was open (drivers, chips)
show devices.txt /data/data/org.andr36oid.usbmode/files/usb-check.txt
show devices.txt /proc/bus/input/devices
# Buttons on this console > Find an unknown button: the last scans, nothing touched and
# the unknown button held (the extra_buttons setting is in the Kernel Tweaks list)
show devices.txt /data/system/andr36oid-gpio-scan-idle.txt /data/system/andr36oid-gpio-scan-held.txt
# built-in controls: rumble motor (pwm, gpio or none) and strength, stick settings
J=/sys/devices/platform/odroidgo3-joypad
show devices.txt $J/rumble $J/rumble_strength $J/rumble_period $J/stick_deadzone $J/stick_cal
show devices.txt /sys/block/mmcblk*/device/name /sys/block/mmcblk*/device/manfid \
	/sys/block/mmcblk*/device/oemid /sys/block/mmcblk*/device/date /sys/block/mmcblk*/size
# the card's ID without its serial number and checksum (see card_id)
for c in /sys/block/mmcblk*/device/cid; do
	[ -r "$c" ] && echo "$c $(card_id "$(timeout 5 cat "$c" 2>/dev/null)" \
		"$(timeout 5 cat "${c%/*}/type" 2>/dev/null)")" >>"$WORK/devices.txt"
done
show devices.txt /sys/block/mmcblk*/device/csd /sys/block/mmcblk*/device/scr \
	/sys/block/mmcblk*/device/type /sys/block/mmcblk*/device/hwrev \
	/sys/block/mmcblk*/device/fwrev /sys/block/mmcblk*/device/preferred_erase_size
# The built-in eMMC some clones carry (Kernel Tweaks > Built-in eMMC storage, which the
# kernel only reads): its partitions with their names, and file system types and labels
# from blkid, no UUIDs. Only read, like everything here.
for d in /sys/block/mmcblk*; do
	case $(readlink -f "$d") in */ff390000.dwmmc/*) ;; *) continue ;; esac
	n=${d##*/}
	{
		echo "== built-in eMMC $n: $(read_value "$d/size" 2>/dev/null) sectors, read-only $(read_value "$d/ro" 2>/dev/null)"
		for p in "$d/$n"p*; do
			[ -d "$p" ] || continue
			pn=${p##*/}
			echo "$pn start $(read_value "$p/start" 2>/dev/null) size $(read_value "$p/size" 2>/dev/null)" \
				"$(read_value "$p/uevent" | sed -n 's/^PARTNAME=/name /p')" \
				"$(timeout 5 blkid "/dev/block/$pn" </dev/null 2>/dev/null |
					grep -o '\(LABEL\|TYPE\)="[^"]*"' | tr '\n' ' ')"
		done
		for b in /sys/block/"$n"boot*; do
			[ -d "$b" ] && echo "${b##*/} size $(read_value "$b/size" 2>/dev/null)"
		done
		echo
	} >>"$WORK/devices.txt"
done
run devices.txt 10 getevent -lp
run devices.txt 10 ip addr
run devices.txt 20 dumpsys input
run devices.txt 20 dumpsys usb
run devices.txt 20 dumpsys ethernet
# Wi-Fi and Bluetooth dumps are left out: they are full of network and device names
run devices.txt 5 settings get global wifi_on
run devices.txt 5 settings get global bluetooth_on
run devices.txt 20 dumpsys audio
run devices.txt 20 dumpsys display
run devices.txt 20 dumpsys SurfaceFlinger
run devices.txt 20 sm list-volumes all

step 7 apps
run apps.txt 20 pm list packages -f --show-versioncode
run apps.txt 20 dumpsys activity activities
run apps.txt 30 dumpsys meminfo
run apps.txt 10 ls -la /data/adb/modules /data/misc/gameconsole
# the first start's setup (gameconsole-setup) and the second card held back until it's done
run apps.txt 5 getprop persist.andr36oid.setup_done
run apps.txt 5 getprop sys.andr36oid.cards_free
run apps.txt 10 tail -n 300 /data/misc/gameconsole/gameconsole-emu.log
run apps.txt 10 settings list global
run apps.txt 10 settings list system
rom_counts >"$WORK/roms.txt"
subsystem_info >"$WORK/subsystem.txt"

step 8 saving
scrub_rules >"$DIR/scrub.sed"
for f in "$WORK"/*; do
	[ -f "$f" ] || continue
	if sed -E -f "$DIR/scrub.sed" "$f" >"$f.s"; then
		mv -f "$f.s" "$f"
	else
		# never save a file that couldn't be cleaned
		rm -f "$f" "$f.s"
		log "couldn't clean ${f##*/}, left out"
	fi
done
rm -f "$DIR/scrub.sed"
readme >"$WORK/README.txt"
# the newest start log that couldn't go to BOOT (startlog_save), already cleaned
# shellcheck disable=SC2012 # names are start-log-<date>, sorted by name
f=$(ls "$START_KEPT"/start-log-* 2>/dev/null | sort | tail -n 1)
[ -n "$f" ] && cp "$f" "$WORK/"
emmc_boot_logs "$WORK"
# the eMMC installer's records, its last answer and the end of its progress
if [ -d /data/misc/andr36oid-emmcinstall ]; then
	mkdir -p "$WORK/emmc-install"
	for f in /data/misc/andr36oid-emmcinstall/state*.json /data/misc/andr36oid-emmcinstall/result.json; do
		[ -f "$f" ] && cp "$f" "$WORK/emmc-install/"
	done
	tail -n 600 /data/misc/andr36oid-emmcinstall/progress.jsonl \
		>"$WORK/emmc-install/progress-end.jsonl" 2>/dev/null
fi

# logs saved when Android's core restarted without a reboot (AdbWatch restartlog, the last 5)
if [ -d /data/misc/andr36oid-restart ]; then
	mkdir -p "$WORK/core-restarts"
	for f in /data/misc/andr36oid-restart/*.log; do
		[ -f "$f" ] && cp "$f" "$WORK/core-restarts/"
	done
fi

if command -v zip >/dev/null 2>&1; then
	FILE=$NAME.zip
else
	FILE=$NAME.tar.gz
fi
# made on /data first; BOOT is writable only for the copy
ZIP=$DIR/$FILE
rm -f "$ZIP"
if ! case $FILE in
	*.zip) (cd "$DIR" && zip -q -r -X "$ZIP" "$NAME") ;;
	*) tar -czf "$ZIP" -C "$DIR" "$NAME" ;;
	esac then
	rm -f "$ZIP"
	log "packing the report failed"
	status "error cant_write"
	boot_result "No problem report: it could not be packed."
	rm -rf "$WORK"
	exit 1
fi
if [ "$SHOWN" = BOOT ] && ! { boot_open && boot_rw; }; then
	log "BOOT can't be written, saving the report elsewhere"
	boot_close
	if ! T=$(target noboot); then
		status "error no_storage"
		rm -rf "$WORK" "$ZIP"
		exit 1
	fi
	ROOT=${T% *}
	SHOWN=${T##* }
fi
mkdir -p "$ROOT/andr36oid-reports"
OUT=$ROOT/andr36oid-reports/$FILE
prune_tmp "$ROOT/andr36oid-reports"
if cp "$ZIP" "$OUT.tmp" && mv -f "$OUT.tmp" "$OUT"; then
	case $ROOT in
	/data/media/*)
		chown -R media_rw:media_rw "$ROOT/andr36oid-reports"
		am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE \
			-d "file:///sdcard/Download/andr36oid-reports/$FILE" >/dev/null 2>&1
		;;
	esac
	# BOOT is small: keep this one and the newest few others, by name (the date
	# in it), not by file time. Never this one: after an empty battery the clock
	# can be behind, and its name then looks older than the others.
	if [ "$SHOWN" = BOOT ]; then
		for f in "$ROOT/andr36oid-reports"/report-*.zip; do
			[ -f "$f" ] && [ "$f" != "$OUT" ] && echo "$f"
		done | sort -r | tail -n +"$BOOT_KEEP_REPORTS" | while IFS= read -r f; do rm -f "$f"; done
	fi
	sync
	log "saved $OUT ($(wc -c <"$OUT") bytes)"
	# Publish the packed file in place, even when there is no room for another copy.
	chown system:system "$ZIP" && chmod 0660 "$ZIP" && mv -f "$ZIP" "$DIR/latest.zip" ||
		log "could not publish the report for Remote Control"
	status "done $SHOWN/andr36oid-reports/$FILE"
	boot_result "Problem report saved: $SHOWN/andr36oid-reports/$FILE"
else
	rm -f "$OUT.tmp"
	log "saving $OUT failed"
	status "error cant_write"
	boot_result "No problem report: $SHOWN/andr36oid-reports/$FILE could not be written."
fi
boot_close
rm -f "$ZIP"
rm -rf "$WORK"
