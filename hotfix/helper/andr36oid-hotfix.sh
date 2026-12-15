#!/system/bin/sh
# Runs after persistent properties are loaded, before zygote. HOTFIX_* overrides
# point the host tests at a fake root, cards and unpacker.

# Capture before directory/property work; read and echo are shell builtins.
TIMING_START=?
IFS=' ' read -r TIMING_START TIMING_IDLE 2>/dev/null < /proc/uptime || TIMING_START=?
TIMING_ACTIVE=

DIR=${HOTFIX_STATE:-/data/misc/andr36oid-hotfix}
BOOT_MNT=${HOTFIX_BOOT_MNT:-/mnt/andr36oid-hotfix-boot}
EASYROMS_MNT=${HOTFIX_EASYROMS_MNT:-/mnt/andr36oid-hotfix-roms}
BOOT_LOCK=${HOTFIX_BOOT_LOCK:-/dev/andr36oid-boot.lock}
UNPACK=${HOTFIX_UNPACK:-/system/bin/andr36oid-hotfix-unpack}
LIB=${HOTFIX_LIB:-/system/etc/andr36oid-hotfix-lib.sh}
SH=${HOTFIX_SH:-/system/bin/sh}
R=${HOTFIX_ROOT:-}
# apply (default): before zygote, apply the hotfixes stored in $CARDS; no card is
# mounted. sync: in the background while Android starts, copy the cards' hotfix
# folders into $CARDS and restart once when that changed what is stored.
MODE=${1:-apply}
CARDS=$DIR/cards
CHANGED=
BOOT=
LOCKED=
MOUNTED=
ROMS_MOUNTED=
APPLYING=
export HOTFIX_DIR HOTFIX_NAME HOTFIX_STORE
umask 077

stamp() {
	[ -n "$TIMING_ACTIVE" ] || return 0
	local up idle
	if [ "$1" = start ]; then
		up=$TIMING_START
	else
		up=?
		IFS=' ' read -r up idle 2>/dev/null < /proc/uptime || up=?
	fi
	echo "timing: uptime=$up pid=$$ phase=$1 ${2:-}" 2>/dev/null >>"$DIR/log" || :
}

cleanup() {
	stamp cleanup.begin
	[ -z "$APPLYING" ] || setprop sys.andr36oid.hotfix.applying 0
	[ -z "$ROMS_MOUNTED" ] || release_roms
	if [ -n "$MOUNTED" ]; then
		stamp boot.umount.begin cleanup
		"$UNPACK" --wait 5 umount "$BOOT_MNT" 2>/dev/null
		stamp boot.umount.end "rc=$? cleanup"
	fi
	[ -z "$LOCKED" ] || rm -rf "$BOOT_LOCK"

    # Exactly one builtin stat on an ordinary boot; no helper/service otherwise.
    # This is after all hotfix children and cleanup, before init releases Wi-Fi.
    if [ "$MODE" = apply ] && [ -e /data/misc/andr36oid-rk915-trial/armed ] && [ -z "${HOTFIX_REEXEC:-}" ]; then
        stamp rk915_trial.begin
        /system/bin/sh /system/etc/andr36oid-rk915-trial-loader.sh || :
        stamp rk915_trial.end
    fi
	stamp end
}
trap 'cleanup' EXIT
trap 'exit 0' HUP INT TERM

release_roms() {
	stamp easyroms.umount.begin
	if ! "$UNPACK" --wait 5 umount "$EASYROMS_MNT" 2>>"$DIR/log"; then
		note "EASYROMS: unmount failed, detaching private mount"
		stamp easyroms.umount.lazy
		"$UNPACK" --wait 5 umount -l "$EASYROMS_MNT" 2>>"$DIR/log" || { stamp easyroms.umount.end failed; return 1; }
	fi
	ROMS_MOUNTED=
	stamp easyroms.umount.end
}

hotfix_folder() {
	local d n
	for d in "$1"/*/; do
		n=${d%/}
		n=${n##*/}
		# Card roots can contain hundreds of game directories. Compare this fixed
		# ASCII name in the shell instead of starting a tr process for each one.
		case "$n" in [hH][oO][tT][fF][iI][xX])
			printf '%s\n' "${d%/}"
			return
		;; esac
	done
}

# Zips made for another build are skipped on every start. Reading that out of a zip
# means copying and unpacking it, about a second each from an SD card, while init
# waits. Remember them by name, size and date instead; a changed file is read again.
remembered() {
	local b s l z m n d
	[ -f "$DIR/skipped" ] || return 1
	while IFS='	' read -r b s l z m n d; do
		if [ "$b" = "$build" ] && [ "$s" = "$source" ] && [ "$l" = "$1" ] && [ "$z" = "$2" ] && [ "$m" = "$3" ] && [ -n "$n" ]; then
			HOTFIX_NAME=$n
			description=$d
			return 0
		fi
	done <"$DIR/skipped"
	return 1
}

remember() {
	# build, source, file name, size, date, hotfix name, description
	case "$1$2$3$4$5$6$7" in *'	'*) return 0 ;; esac
	[ -n "$4" ] && [ -n "$5" ] && [ -n "$6" ] || return 0
	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "$6" "$7" >>"$DIR/work/skipped"
}

collect() {
	local folder zip bytes lower mtime
	source=$2
	folder=$(hotfix_folder "$1")
	[ -n "$folder" ] || return 0
	for zip in "$folder/"*.fix.zip; do
		[ -f "$zip" ] || continue
		HOTFIX_NAME=$(printf '%s' "${zip##*/}" | tr '\t\r\n' '___')
		description=
		lower=$(printf '%s' "${zip##*/}" | tr '[:upper:]' '[:lower:]')
		if [ "$source" = EASYROMS ] && [ -e "$DIR/work/boot-files/$lower" ]; then
			status skipped duplicate
			continue
		fi
		[ "$source" != BOOT ] || mkdir -p "$DIR/work/boot-files/$lower"
		count=$((count + 1))
		if [ "$count" -gt 16 ]; then status skipped limit; continue; fi
		bytes=$("$UNPACK" --wait 5 stat -c '%s %Y' "$zip" 2>>"$DIR/log")
		mtime=${bytes#* }
		bytes=${bytes%% *}
		case $bytes in ''|*[!0-9]*) status failed storage; continue ;; esac
		case $mtime in ''|*[!0-9]*) mtime= ;; esac
		if [ -n "$mtime" ] && [ -n "$version" ] && [ -n "$incremental" ] && remembered "$lower" "$bytes" "$mtime"; then
			remember "$build" "$source" "$lower" "$bytes" "$mtime" "$HOTFIX_NAME" "$description"
			if [ "$source" = BOOT ]; then
				mkdir -p "$DIR/work/boot-names/$HOTFIX_NAME"
			elif [ -e "$DIR/work/boot-names/$HOTFIX_NAME" ]; then
				status skipped duplicate
				continue
			fi
			if [ -n "$reason" ]; then status skipped "$reason"; else status skipped build; fi
			continue
		fi
		if [ "$bytes" -gt "$3" ]; then status failed invalid; continue; fi
		if [ "$((staged + bytes))" -gt 268435456 ]; then status skipped limit; continue; fi
		if "$UNPACK" --wait 10 cp "$zip" "$DIR/work/$source/" 2>>"$DIR/log"; then
			staged=$((staged + bytes))
			[ -z "$mtime" ] || printf '%s\t%s\t%s\n' "$lower" "$bytes" "$mtime" >"$DIR/work/$source/${zip##*/}.seen"
		else
			rm -f "$DIR/work/$source/${zip##*/}"
			status failed storage
		fi
	done
}

easyroms_collect() {
	local dev
	stamp easyroms.check.begin
	if [ "$(getprop sys.andr36oid.easyroms.ready)" != 1 ]; then
		note "EASYROMS: lookup not ready, skipping"
		stamp easyroms.check.end not_ready
		return 0
	fi
	dev=$(getprop sys.andr36oid.easyroms.dev)
	case $dev in
	'') note "EASYROMS: no partition on this install"; stamp easyroms.check.end absent; return 0 ;;
	*/*) note "EASYROMS: invalid device, skipping"; stamp easyroms.check.end invalid; return 0 ;;
	mmcblk[0-9]*p7) ;;
	*) note "EASYROMS: invalid device, skipping"; stamp easyroms.check.end invalid; return 0 ;;
	esac
	dev=$R/dev/block/$dev
	# Read the exFAT dirty/error flags without repairing or writing the card.
	if ! "$UNPACK" --wait 5 "$UNPACK" --check-exfat "$dev" 2>>"$DIR/log"; then
		note "EASYROMS: dirty or unreadable, skipping"
		stamp easyroms.check.end failed
		return 0
	fi
	stamp easyroms.check.end clean
	stamp easyroms.mount.begin
	mkdir -p "$EASYROMS_MNT" || { stamp easyroms.mount.end mkdir_failed; return 0; }
	# vold uses the in-kernel exfat driver, with these flags and media_rw's mask.
	if "$UNPACK" --wait 5 mount -t exfat -o ro,nodev,nosuid,noexec,noatime,uid=0,gid=1023,fmask=0007,dmask=0007 "$dev" "$EASYROMS_MNT" 2>>"$DIR/log"; then
		ROMS_MOUNTED=1
		stamp easyroms.mount.end mounted
		stamp easyroms.scan.begin
		collect "$EASYROMS_MNT" EASYROMS 134217728
		stamp easyroms.scan.end
		release_roms || return 1
	else
		stamp easyroms.mount.end failed
		note "EASYROMS: read-only mount failed or timed out, skipping"
		# A timeout may have arrived just as mount succeeded.
		stamp easyroms.umount.begin mount_failure
		"$UNPACK" --wait 5 umount -l "$EASYROMS_MNT" 2>/dev/null
		stamp easyroms.umount.end "rc=$? mount_failure"
	fi
	return 0
}

boot_mount() {
	stamp lock.begin
	if [ -n "${HOTFIX_BOOT:-}" ]; then
		BOOT=$HOTFIX_BOOT
		stamp lock.end override
		stamp boot.mount.begin override
		stamp boot.mount.end override
		return 0
	fi
	local n=0 pid dev devs
	while ! mkdir "$BOOT_LOCK" 2>/dev/null; do
		pid=$(cat "$BOOT_LOCK/pid" 2>/dev/null)
		if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
			rm -rf "$BOOT_LOCK"
			continue
		fi
		n=$((n + 1))
		[ "$n" -gt 150 ] && { stamp lock.end "timeout polls=$n"; return 1; }
		sleep 0.2
	done
	LOCKED=1
	echo $$ >"$BOOT_LOCK/pid"
	stamp lock.end "acquired polls=$n"
	stamp boot.mount.begin
	grep -o ' /mnt/andr36oid-[a-z]*-boot ' /proc/mounts 2>/dev/null | while read -r m; do
		"$UNPACK" --wait 5 umount "$m" 2>/dev/null
	done
	# The system disk, including an eMMC install with /data on a separate SD card.
	case $(getprop ro.boot.boot_devices) in
	ff390000.dwmmc) devs="$R/dev/block/platform/ff390000.dwmmc/by-name/BOOT $R/dev/block/mmcblk2p1" ;;
	''|ff370000.dwmmc) devs="$R/dev/block/platform/ff370000.dwmmc/by-name/BOOT $R/dev/block/mmcblk0p1" ;;
	*) stamp boot.mount.end unknown_disk; return 1 ;;
	esac
	mkdir -p "$BOOT_MNT" || { stamp boot.mount.end mkdir_failed; return 1; }
	for dev in ${HOTFIX_BOOT_DEVS:-$devs}; do
		[ -e "$dev" ] || continue
		# Bounded via the unpacker like the EASYROMS mount: init blocks on
		# this script, so an unbounded mount on a failing/counterfeit card
		# would hang early boot before zygote.
		"$UNPACK" --wait 5 mount -t vfat -o ro,noatime "$dev" "$BOOT_MNT" 2>>"$DIR/log" || continue
		BOOT=$BOOT_MNT
		MOUNTED=1
		stamp boot.mount.end mounted
		return 0
	done
	stamp boot.mount.end unavailable
	return 1
}

# The EASYROMS folder as vold mounted it, waiting for vold up to HOTFIX_ROMS_WAIT
# seconds. A second private mount of the same exFAT card next to vold's could make
# vold's mount fail, so the sync only reads vold's. Empty when there is none.
easyroms_dir() {
	local dev majmin n=0 wait=${HOTFIX_ROMS_WAIT:-90} dir
	if [ -n "${HOTFIX_EASYROMS_DIR:-}" ]; then printf '%s\n' "$HOTFIX_EASYROMS_DIR"; return 0; fi
	while [ "$(getprop sys.andr36oid.easyroms.ready)" != 1 ]; do
		n=$((n + 1)); [ "$n" -gt "$wait" ] && return 1; sleep 1
	done
	dev=$(getprop sys.andr36oid.easyroms.dev)
	case $dev in mmcblk[0-9]*p7) ;; *) return 1 ;; esac
	read -r majmin <"$R/sys/class/block/$dev/dev" 2>/dev/null || return 1
	majmin=$(printf '%s' "$majmin" | tr : ,)
	while :; do
		while read -r src dir rest; do
			[ "$src" = "/dev/block/vold/public:$majmin" ] && { printf '%s\n' "$dir"; return 0; }
		done <"${HOTFIX_MOUNTS:-/proc/mounts}"
		n=$((n + 1)); [ "$n" -gt "$wait" ] && return 1; sleep 1
	done
}

# Copies the hotfixes in the hotfix folder under $1 (source $2, files up to $3 bytes)
# into $CARDS/$2/hotfix and removes stored ones that are no longer on the card. A
# file is copied again when its size or date on the card changed. CHANGED=1 when
# anything was copied or removed.
sync_from() {
	local folder zip name bytes mtime n=0 total=0 dest=$CARDS/$2/hotfix
	mkdir -p "$dest" "$DIR/sync-keep/$2" "$DIR/sync-tmp" || return 0
	folder=$(hotfix_folder "$1")
	if [ -n "$folder" ]; then
		for zip in "$folder/"*.fix.zip; do
			[ -f "$zip" ] || continue
			name=${zip##*/}
			n=$((n + 1))
			# The start's status shows what the sync left out, as the early run used to.
			HOTFIX_NAME=$(printf '%s' "$name" | tr '\t\r\n' '___')
			description=
			source=$2
			if [ "$n" -gt 16 ]; then status skipped limit; continue; fi
			bytes=$("$UNPACK" --wait 5 stat -c '%s %Y' "$zip" 2>>"$DIR/log") || continue
			mtime=${bytes#* }
			bytes=${bytes%% *}
			case $bytes in ''|*[!0-9]*) continue ;; esac
			if [ "$bytes" -gt "$3" ]; then status failed invalid; continue; fi
			if [ "$((total + bytes))" -gt 268435456 ]; then status skipped limit; continue; fi
			total=$((total + bytes))
			mkdir -p "$DIR/sync-keep/$2/$name"
			[ -f "$dest/$name" ] && [ "$(cat "$dest/$name.card" 2>/dev/null)" = "$bytes $mtime" ] && continue
			rm -f "$DIR/sync-tmp/$name"
			if "$UNPACK" --wait 60 cp "$zip" "$DIR/sync-tmp/" 2>>"$DIR/log" && mv -f "$DIR/sync-tmp/$name" "$dest/$name"; then
				printf '%s %s\n' "$bytes" "$mtime" >"$dest/$name.card"
				CHANGED=1
				note "sync $2/$name: copied"
			else
				rm -f "$DIR/sync-tmp/$name"
				status failed storage
			fi
		done
	fi
	for zip in "$dest/"*.fix.zip; do
		[ -f "$zip" ] || continue
		[ -e "$DIR/sync-keep/$2/${zip##*/}" ] && continue
		rm -f "$zip" "$zip.card"
		CHANGED=1
		note "sync $2/${zip##*/}: removed, no longer on the card"
	done
}

# Restarts once so the start that follows applies what the sync stored: only before
# Android has finished starting, never on a safe start or with hotfixes paused, and
# at most twice in a row.
sync_restart() {
	local n
	if [ "$(getprop ro.boot.andr36oid_safe)" = 1 ]; then note "sync: safe start, the hotfixes apply at the next start"; return 0; fi
	case $(getprop persist.andr36oid.hotfix.paused) in crash|1) note "sync: hotfixes are paused, not restarting"; return 0 ;; esac
	n=$(cat "$DIR/sync-restarts" 2>/dev/null)
	case $n in [0-9]) ;; *) n=0 ;; esac
	if [ "$n" -ge 2 ]; then note "sync: the cards changed the stored hotfixes on two starts in a row, not restarting again"; return 0; fi
	if [ "$(getprop sys.boot_completed)" = 1 ]; then note "sync: Android already started, the hotfixes apply at the next start"; return 0; fi
	echo $((n + 1)) >"$DIR/sync-restarts"
	note "sync: the stored hotfixes changed, restarting to apply them"
	setprop sys.powerctl reboot,hotfix
}

sync_cards() {
	local boot_id roms
	boot_id=$(cat /proc/sys/kernel/random/boot_id)
	[ "$(cat "$DIR/synced" 2>/dev/null)" = "$boot_id" ] && return 0
	echo "$boot_id" >"$DIR/synced"
	rm -rf "$DIR/sync-keep" "$DIR/sync-tmp"
	if boot_mount; then
		sync_from "$BOOT" BOOT 67108864
		if [ -n "$MOUNTED" ]; then "$UNPACK" --wait 5 umount "$BOOT_MNT" 2>>"$DIR/log"; MOUNTED=; fi
		if [ -n "$LOCKED" ]; then rm -rf "$BOOT_LOCK"; LOCKED=; fi
	else
		note "sync: BOOT not readable, keeping the stored BOOT hotfixes"
	fi
	if roms=$(easyroms_dir); then
		sync_from "$roms" EASYROMS 134217728
	else
		note "sync: EASYROMS not mounted, keeping the stored EASYROMS hotfixes"
	fi
	rm -rf "$DIR/sync-keep" "$DIR/sync-tmp"
	if [ -n "$CHANGED" ]; then sync_restart; else rm -f "$DIR/sync-restarts"; fi
}

# Any hotfix stored by an earlier sync.
stored_any() {
	local zip
	for zip in "$CARDS"/*/hotfix/*.fix.zip; do
		[ -f "$zip" ] && return 0
	done
	return 1
}

note() {
	log -t andr36oid-hotfix "$*"
	printf '%s\n' "$*" >>"$DIR/log"
}

status() {
	# TSV: name, result, reason code, description, source.
	printf '%s\t%s\t%s\t%s\t%s\n' "$HOTFIX_NAME" "$1" "$2" "$description" "$source" >>"$DIR/status"
	note "$source/$HOTFIX_NAME: $1 ($2)"
	[ "$2" != duplicate ] || note "BOOT wins over EASYROMS for $HOTFIX_NAME"
}

# This part runs before zygote on every start and usually has nothing to do. A program started here
# costs about 30 ms on the console, so the paths that end early use shell builtins only.
if [ ! -d "$DIR" ]; then
	mkdir -p "$DIR" || exit 0
	chown root:system "$DIR"
	chmod 0750 "$DIR"
fi
if [ "$MODE" = sync ]; then
	sync_cards
	exit 0
fi
boot_id=
IFS= read -r boot_id 2>/dev/null </proc/sys/kernel/random/boot_id || boot_id=$(cat /proc/sys/kernel/random/boot_id)
# No mounts survive a restart. Never remove this directory during the same boot.
started=
[ ! -e "$DIR/started" ] || IFS= read -r started 2>/dev/null <"$DIR/started" || :
[ -n "$started" ] && [ "$started" = "$boot_id" ] && exit 0
# The work folders of the last start: emptied and made again only when something is to be done,
# or when the last start left something in them.
work_reset() {
	rm -rf "$DIR/work" "$DIR/bind"
	mkdir -p "$DIR/work/BOOT" "$DIR/work/EASYROMS" "$DIR/work/boot-files" "$DIR/work/boot-names" "$DIR/bind"
}
work_leftover() {
	local entry
	for entry in "$DIR/bind"/* "$DIR/work"/*/* "$DIR/work/skipped"; do
		[ -e "$entry" ] && return 0
	done
	return 1
}
! work_leftover || work_reset || exit 0
print -r -- "$boot_id" >"$DIR/started"
status_new=
[ -f "$DIR/status" ] && [ -f "$DIR/log" ] || status_new=1
: >"$DIR/status"
: >"$DIR/log"
if [ -n "$status_new" ]; then
	# Emptying a file keeps its owner and mode; only new files need them set.
	chown root:system "$DIR/status" "$DIR/log"
	chmod 0640 "$DIR/status" "$DIR/log"
fi
TIMING_ACTIVE=1
stamp start
# Nothing stored and no older applier asking: done, without a mount or a property.
if [ -z "${HOTFIX_REEXEC:-}" ] && ! stored_any; then
	stamp stored.none
	exit 0
fi
# The five properties the quiet check and the run below read, through the native reader in one
# program start ("name<TAB>value" lines) instead of one getprop each. Without the reader each is
# asked for on its own. (Cutting them out of a full getprop listing in the shell took 15 s.)
PROPS=${HOTFIX_PROPS:-/system/bin/andr36oid-guest}
P_VERSION= P_INCREMENTAL= P_PAUSED= P_SAFE= P_TRIES=
props_read() {
	local answer key value
	if [ -x "$PROPS" ] && answer=$("$PROPS" --properties get 2>/dev/null <<EOF_KEYS
ro.andr36oid.version
ro.product.build.version.incremental
persist.andr36oid.hotfix.paused
ro.boot.andr36oid_safe
persist.andr36oid.hotfix.tries
EOF_KEYS
	) && [ -n "$answer" ]; then
		while IFS='	' read -r key value; do
			case $key in
			ro.andr36oid.version) P_VERSION=$value ;;
			ro.product.build.version.incremental) P_INCREMENTAL=$value ;;
			persist.andr36oid.hotfix.paused) P_PAUSED=$value ;;
			ro.boot.andr36oid_safe) P_SAFE=$value ;;
			persist.andr36oid.hotfix.tries) P_TRIES=$value ;;
			esac
		done <<EOF_ANSWER
$answer
EOF_ANSWER
		return 0
	fi
	P_VERSION=$(getprop ro.andr36oid.version)
	P_INCREMENTAL=$(getprop ro.product.build.version.incremental)
	P_PAUSED=$(getprop persist.andr36oid.hotfix.paused)
	P_SAFE=$(getprop ro.boot.andr36oid_safe)
	P_TRIES=$(getprop persist.andr36oid.hotfix.tries)
}
props_read
# Quiet start: same build, same stored zips, same pause and safe-start state as the last
# start, and that start ran nothing (every zip was skipped). Its status stays; no zip is
# looked at again. About a second per start on a console carrying hotfixes for other builds.
quiet_sig=
if [ -z "${HOTFIX_REEXEC:-}" ]; then
	quiet_sig="$P_VERSION|$P_INCREMENTAL|$P_PAUSED|$P_SAFE|$P_TRIES
$(stat -c '%n %s %Y' "$CARDS"/*/hotfix/*.fix.zip 2>/dev/null)"
	if [ -f "$DIR/quiet" ] && [ -f "$DIR/quiet.status" ] && [ "$(<"$DIR/quiet")" = "$quiet_sig" ]; then
		quiet_status=$(<"$DIR/quiet.status")
		[ -z "$quiet_status" ] || print -r -- "$quiet_status" >"$DIR/status"
		stamp quiet
		exit 0
	fi
	rm -f "$DIR/quiet" "$DIR/quiet.status"
fi
work_reset || exit 0
stamp properties.begin

version=$P_VERSION
incremental=$P_INCREMENTAL
build=$version'|'$incremental
note "running build: $build"
reason=
case $P_PAUSED in
crash) reason=paused ;;
1) reason=disabled ;;
esac
tries=$P_TRIES
case $tries in 1|2) ;; *) tries=0 ;; esac
# HOTFIX_REEXEC: a hotfix on an older release ran us (a newer applier) to apply
# build=any hotfixes its applier skipped. The applier that ran us already counted
# this start and judged the crash-pause, so we must not count or pause again.
if [ -z "$HOTFIX_REEXEC" ] && [ -z "$reason" ] && [ "$tries" -ge 2 ]; then
	if setprop persist.andr36oid.hotfix.paused crash; then
		setprop persist.andr36oid.hotfix.tries 0
	fi
	reason=paused
	note "two starts did not finish, pausing hotfixes"
fi
# A safe start still records the pause after two failed starts.
if [ "$P_SAFE" = 1 ]; then reason=safe; fi
stamp properties.end
count=0
staged=0
if [ -n "${HOTFIX_REEXEC:-}" ]; then
	# An older release's applier ran us: it read the cards itself, so do as it did.
	source=BOOT
	if boot_mount; then
		stamp boot.scan.begin
		collect "$BOOT" BOOT 67108864
		stamp boot.scan.end
	else
		HOTFIX_NAME=BOOT
		description=
		status skipped unavailable
	fi
	stamp boot.umount.begin
	if [ -n "$MOUNTED" ]; then
		"$UNPACK" --wait 5 umount "$BOOT_MNT" 2>>"$DIR/log"
		stamp boot.umount.end "rc=$?"
		MOUNTED=
	else
		stamp boot.umount.end skipped
	fi
	if [ -n "$LOCKED" ]; then rm -rf "$BOOT_LOCK"; LOCKED=; fi
	easyroms_collect || exit 0
else
	stamp stored.scan.begin
	source=BOOT
	collect "$CARDS/BOOT" BOOT 67108864
	source=EASYROMS
	collect "$CARDS/EASYROMS" EASYROMS 134217728
	stamp stored.scan.end
fi

stamp apply.begin
count=0
used=0
counted=
for zip in "$DIR/work/BOOT/"*.fix.zip "$DIR/work/EASYROMS/"*.fix.zip; do
	[ -f "$zip" ] || continue
	source=${zip%/*}
	source=${source##*/}
	count=$((count + 1))
	HOTFIX_NAME=$(printf '%s' "${zip##*/}" | tr '\t\r\n' '___')
	description=
	HOTFIX_DIR=$DIR/work/$count
	HOTFIX_STORE=$DIR/bind/$count
	if ! size=$("$UNPACK" --wait 10 "$UNPACK" "$zip" "$HOTFIX_DIR" "$((268435456 - used))" 2>>"$DIR/log"); then
		rm -rf "$HOTFIX_DIR"
		status failed invalid
		continue
	fi
	case $size in ''|*[!0-9]*) status failed invalid; continue ;; esac
	used=$((used + size))
	wanted=
	while IFS='=' read -r key value; do
		case $key in
		name) HOTFIX_NAME=$value ;;
		description) description=$value ;;
		build) wanted=$value ;;
		esac
	done <"$HOTFIX_DIR/manifest.txt"
	if [ "$source" = BOOT ]; then
		mkdir -p "$DIR/work/boot-names/$HOTFIX_NAME"
	elif [ -e "$DIR/work/boot-names/$HOTFIX_NAME" ]; then
		status skipped duplicate
		continue
	fi
	if [ -n "$reason" ]; then status skipped "$reason"; continue; fi
	if [ "$wanted" = any ]; then
		note "$HOTFIX_NAME: build=any, applies to every build"
	elif [ -z "$version" ] || [ -z "$incremental" ] || [ "$wanted" != "$build" ]; then
		if [ -n "$version" ] && [ -n "$incremental" ] && IFS='	' read -r seen_name seen_bytes seen_mtime <"$zip.seen"; then
			remember "$build" "$source" "$seen_name" "$seen_bytes" "$seen_mtime" "$HOTFIX_NAME" "$description"
		fi 2>/dev/null
		status skipped build
		continue
	fi
	if [ -z "$counted" ] && [ -z "$HOTFIX_REEXEC" ]; then
		# Write before running anything: even a power cut in the first hotfix counts.
		if ! setprop persist.andr36oid.hotfix.tries "$((tries + 1))"; then
			status skipped counter
			continue
		fi
		counted=1
	fi
	mkdir -p "$HOTFIX_STORE" || { status failed storage; continue; }
	APPLYING=1
	setprop sys.andr36oid.hotfix.applying 1
	note "$HOTFIX_NAME: starting"
	ran_any=1
	"$UNPACK" --run "$SH" "$LIB" >>"$DIR/log" 2>&1
	result=$?
	setprop sys.andr36oid.hotfix.applying 0
	APPLYING=
	case $result in
	0) status ran ok ;;
	124|137) status failed timeout ;;
	*) status failed exit ;;
	esac
done
stamp apply.end
if [ -z "${ran_any:-}" ] && [ -n "$quiet_sig" ]; then
	cat "$DIR/status" >"$DIR/quiet.status" && printf '%s' "$quiet_sig" >"$DIR/quiet"
fi
rm -rf "$DIR/work/BOOT" "$DIR/work/EASYROMS"
if [ -f "$DIR/work/skipped" ]; then
	mv -f "$DIR/work/skipped" "$DIR/skipped"
else
	rm -f "$DIR/skipped"
fi
# Nothing ran, so nothing is bound from these folders: leave none behind, and the next
# start has nothing to tidy before its quiet check.
[ -n "${ran_any:-}" ] || rm -rf "$DIR/work" "$DIR/bind"
exit 0
