#!/system/bin/sh
# shellcheck shell=ksh
#
# No I/O scheduler on the eMMC parts Android never uses, so their request sets are
# freed: every scheduler slot holds an 8 KiB scatter list (kmalloc-8k).
#   - the eMMC boot areas (mmcblkNboot0/boot1): always;
#   - the eMMC itself: only when nothing of Android's runs from it (started from the
#     SD card). Measured on the R36 Ultra: -1.9 MB and -0.9 MB.
# The disk Android runs from is never touched, whatever its number: block numbers
# differ between kernel lines and consoles, so the disks in use are found from the
# partitions they hold (by-name links, mounts, device-mapper parents), never from a
# fixed name. An eMMC is a disk whose card type is MMC (SD cards say SD).
# "none" only drops the reordering; reads and writes keep working (eMMC install
# wizard, USB drive mode). Run by init in the background at "on boot".
# Paths can move for the host test.

SYS=${MMCIDLE_SYS:-/sys/block}
BYNAME=${MMCIDLE_BYNAME:-/dev/block/by-name}
MOUNTS=${MMCIDLE_MOUNTS:-/proc/mounts}
DEVSYS=${MMCIDLE_DEVSYS:-/sys/dev/block}
READLINK=${MMCIDLE_READLINK:-/system/bin/readlink}

used=" "

# disk_of <block node name> : prints the whole disk (mmcblk0 for mmcblk0p2)
disk_of() {
	local n
	n=$1
	case $n in
	mmcblk[0-9]*p[0-9]*) echo "${n%p*}" ;;
	mmcblk[0-9]*boot[0-9]) echo "${n%boot*}" ;;
	mmcblk[0-9]*) echo "$n" ;;
	*) return 1 ;;
	esac
}

# mark <block node name> : the disk holding it (or, for dm-N, its parents) is in use
mark() {
	local n d s
	n=$1
	case $n in
	dm-[0-9]*)
		for s in "$SYS/$n"/slaves/*; do
			[ -e "$s" ] && mark "${s##*/}"
		done
		return
		;;
	esac
	d=$(disk_of "$n") || return
	case $used in *" $d "*) ;; *) used="$used$d " ;; esac
}

# mark_link <path> : a by-name link, or a /dev/block node as /proc/mounts names it
mark_link() {
	local p
	p=$1
	if [ -L "$p" ]; then
		p=$("$READLINK" -f "$p" 2>/dev/null) || return
	fi
	mark "${p##*/}"
}

# is_emmc <disk> : card type MMC
is_emmc() {
	local t
	t=
	read -r t <"$SYS/$1/device/type" 2>/dev/null
	[ "$t" = MMC ]
}

# no_sched <block name> : scheduler none, unless it is none already
no_sched() {
	local f cur
	f=$SYS/$1/queue/scheduler
	[ -w "$f" ] || return 0
	cur=
	read -r cur <"$f" 2>/dev/null
	case " $cur " in *" [none] "*) return 0 ;; esac
	echo none >"$f" 2>/dev/null
}

main() {
	local known n src d b
	known=0
	# system first: the eMMC is only considered once its disk is known for sure
	for n in system userdata a36data metadata vendor cache BOOT; do
		[ -e "$BYNAME/$n" ] || continue
		b=$used
		mark_link "$BYNAME/$n"
		[ "$n" = system ] && [ "$used" != "$b" ] && known=1
	done
	while read -r src _; do
		case $src in
		# vold's nodes (public:179,65) name the partition by its numbers
		/dev/block/vold/*:*,*)
			n=${src##*:}
			mark_link "$DEVSYS/${n%,*}:${n#*,}"
			;;
		/dev/block/*) mark_link "$src" ;;
		esac
	done <"$MOUNTS"
	for d in "$SYS"/mmcblk*; do
		n=${d##*/}
		case $n in *boot[0-9]|*rpmb|*p[0-9]*) continue ;; esac
		is_emmc "$n" || continue
		for b in "$SYS/${n}boot0" "$SYS/${n}boot1"; do
			[ -e "$b" ] && no_sched "${b##*/}"
		done
		# the eMMC itself only when the system disk was found and it is another one
		[ $known = 1 ] || continue
		case $used in *" $n "*) continue ;; esac
		no_sched "$n"
	done
	return 0
}

main
