#!/system/bin/sh
# shellcheck shell=ksh
# Own g1 only while storage is lent to the computer. The journal survives a
# helper crash; the app's process identity is a lease, never a saved preference.

SYS=${USB_DRIVE_SYS:-/sys/class/block}
DEV=${USB_DRIVE_DEV:-/dev/block}
G=${USB_DRIVE_GADGET:-/config/usb_gadget/g1}
STATE=${USB_DRIVE_STATE:-/data/misc/andr36oid-usb-drive}
MOUNTS=${USB_DRIVE_MOUNTS:-/proc/self/mountinfo}
FSTABS=${USB_DRIVE_FSTABS:-/vendor/etc}
MEDIA=${USB_DRIVE_MEDIA:-/mnt/media_rw}
OTG=${USB_DRIVE_OTG:-/sys/devices/platform/ff2c0000.syscon/ff2c0000.syscon:usb2-phy@100/otg_mode}
POWER=${USB_DRIVE_POWER:-/sys/class/power_supply}
DT=${USB_DRIVE_DT:-/proc/device-tree}
BOOT_ID=${USB_DRIVE_BOOT_ID:-/proc/sys/kernel/random/boot_id}
P=sys.andr36oid.usbdrive
F=$G/functions/mass_storage.andr36oid
CONTROLLER=${USB_DRIVE_CONTROLLER:-/system/bin/andr36oid-controller}
FFS=${USB_DRIVE_FFS:-/dev/usb-ffs/xinput}
FLIPPER_FFS=${USB_DRIVE_FLIPPER_FFS:-/dev/usb-ffs/flipper}
WEBUSB_URL=https://github.com/andr36oid

error=
log_step() { log -t andr36oid-usb-drive "$*" || true; }
put() {
	local err
	if err=$(printf '%s\n' "$2" 2>&1 >"$1"); then return 0; fi
	err=$(printf '%s' "$err" | LC_ALL=C tr -cd '[:print:]' | cut -c1-80)
	log_step "write failed: $1${err:+: }$err"
	[ -z "${STATE:-}" ] || printf 'write failed: %s%s\n' "$1" "${err:+: $err}" >"$STATE/step-detail" 2>/dev/null || true
	return 1
}
# f_midi registers its ALSA card (we name it "ar36midi") and the kernel frees the
# old card asynchronously. A midi.pads removed at the end of one session can leave
# the card around for a moment; creating midi.pads again before it is gone fails
# with a sysfs "File exists" (the "USB music never works after another mode"
# symptom). Wait for the card node itself. The old path here,
# /sys/devices/virtual/android_usb/android0/f_midi, belongs to the legacy android
# composite driver; this gadget is pure configfs so it never existed, which made
# the wait return instantly and never actually wait.
MIDI_STALE=/proc/asound/ar36midi
wait_midi_clear() {
	local n=0
	while [ -e "$MIDI_STALE" ] && [ "$n" -lt 30 ]; do
		sleep 0.1; n=$((n + 1))
	done
}
mkfun() {
	# Create a gadget function directory, always leaving a message that names the
	# function. The kernel can emit its own log while mkdir runs, so the captured
	# reason sometimes sanitises to nonsense; leading with the function name means a
	# failure is still identifiable even when the tail is unreadable. A stale function
	# from an earlier session shows up here as a plain "File exists".
	local err base=${1##*/}
	if err=$(mkdir "$1" 2>&1); then return 0; fi
	case $err in
	*[Ee]xist*)
		# A lingering fixed-name resource (f_midi's sound card is the known one)
		# can still be tearing down; give it a moment and try the create once more.
		wait_midi_clear
		if err=$(mkdir "$1" 2>&1); then return 0; fi
		;;
	esac
	err=$(printf '%s' "$err" | LC_ALL=C tr -cd '[:print:]' | cut -c1-90)
	err="could not create USB function $base${err:+: $err}"
	log_step "$err"
	[ -z "${STATE:-}" ] || printf '%s\n' "$err" >"$STATE/step-detail" 2>/dev/null || true
	return 1
}
clear_stale_functions() {
	# A previous session that looked like it tore down cleanly can still leave a
	# gadget function (or a kernel resource behind one) that makes the next session's
	# function creation fail -- the "only the first USB mode works per boot" symptom.
	# The UDC is already unbound and remove_links has dropped the config symlinks by
	# the time configure_drive runs, so these directories are free to remove. Best
	# effort: if something refuses to go, mkfun reports it by name further down.
	local lun function mp
	if [ -d "$F" ]; then
		for lun in "$F"/lun.*; do
			[ ! -d "$lun" ] || put "$lun/file" '' 2>/dev/null || true
		done
		for lun in "$F"/lun.[1-9]*; do
			[ ! -d "$lun" ] || rmdir "$lun" 2>/dev/null || true
		done
		rmdir "$F" 2>/dev/null || true
	fi
	for mp in "$FFS" "$FLIPPER_FFS"; do
		if awk -v p="$mp" '$5==p{f=1} END{exit !f}' "$MOUNTS" 2>/dev/null; then
			umount "$mp" 2>/dev/null || true
		fi
	done
	for function in ffs.flipper ffs.xinput hid.andr36oid hid.keyboard hid.mouse \
		hid.media midi.pads acm.echo uac2.speaker ncm.link rndis.link; do
		[ ! -d "$G/functions/$function" ] || rmdir "$G/functions/$function" 2>/dev/null || true
	done
	# midi.pads' sound card is freed asynchronously; wait it out here so the next
	# configure does not race it and fail to recreate midi.pads.
	wait_midi_clear
	return 0
}
fail() {
	local detail
	log_step "failed: $1"
	if [ -z "$error" ]; then error=$1; detail=
	else detail=$(prop detail); fi
	if [ -z "$detail" ]; then
		if [ -s "${STATE:-}/step-detail" ]; then
			detail=$(LC_ALL=C tr -cd '[:print:]' <"$STATE/step-detail" | cut -c1-90)
		else
			detail=$(tail -n 20 "$STATE/session-step.log" 2>/dev/null | LC_ALL=C tr -cd '[:print:]\n' |
			    awk 'NF {line=$0} END {print substr(line,1,90)}')
		fi
		[ -n "$detail" ] || detail="$1 failed (exit ${2:-1})"
	fi
	setprop "$P.detail" "$detail"
	# Keep the diagnostic alias populated for the existing device repro commands.
	setprop "$P.vdetail" "$detail"
	setprop "$P.error" "$error"
	if [ -d "$STATE" ]; then printf '%s: %s\n' "$error" "$detail" >>"$STATE/session.log"; fi
	return 1
}

step() {
	local rc
	log_step "$1"
	setprop "$P.stage" "$1"
	if [ "${step_depth:-0}" = 0 ]; then : >"$STATE/session-step.log"; rm -f "$STATE/step-detail"; fi
	step_depth=$((${step_depth:-0} + 1))
	if "$@" 2>>"$STATE/session-step.log"; then rc=0; else rc=$?; fi
	step_depth=$((step_depth - 1))
	if [ "$rc" != 0 ]; then fail "$1" "$rc" || true; fi
	if [ "$step_depth" = 0 ]; then cat "$STATE/session-step.log" >>"$STATE/session.log"; fi
	return "$rc"
}
prop() { getprop "$P.$1"; }
status() { log_step "state: $1"; setprop "$P.state" "$1"; }
block_node() { [ -b "$DEV/$1" ]; }

# Use vold's selected public volume and its actual mount, never a label or an
# app-supplied path. Keep this separate from the block export's unmount scope.
image_root() {
	local node numbers record volume_state uuid point partname
	[ "$(getprop sys.andr36oid.easyroms.ready)" = 1 ] || return 1
	node=$(getprop sys.andr36oid.easyroms.dev)
	case $node in mmcblk[0-9]p7) ;; *) return 1 ;; esac
	[ "$(cat "$SYS/$node/partition")" = 7 ] || return 1
	partname=$(sed -n 's/^PARTNAME=//p' "$SYS/$node/uevent")
	case $partname in ''|EASYROMS) ;; *) return 1 ;; esac
	# Confirm this is the active Android/data card, as for partition sharing.
	(layout && case $protected in *" ${node%p7} "*) ;; *) exit 1 ;; esac) || return 1
	numbers=$(cat "$SYS/$node/dev") || return 1
	case $numbers in ''|*[!0-9:]*) return 1 ;; esac
	sm list-volumes all >"$STATE/image-volumes" || return 1
	record=$(awk -v id="public:$(printf '%s' "$numbers" | tr : ,)" '
	    $1==id && ($2=="mounted" || $2=="mounted_ro") {print $2 " " $3}' "$STATE/image-volumes")
	volume_state=${record%% *} uuid=${record#* }
	case $uuid in ''|*[!a-zA-Z0-9_-]*) return 1 ;; esac
	point=$MEDIA/$uuid
	[ -d "$point" ] && [ "$(readlink -f "$point")" = "$point" ] || return 1
	# Escaped mount paths, bind roots and duplicate mounts are refused.
	easy_mount=$(awk -v dev="$numbers" -v point="$point" '
	    $3==dev && $4=="/" && $5==point {print $1}' "$MOUNTS")
	case $easy_mount in ''|*[!0-9]*) return 1 ;; esac
	easy_root=$point easy_disk=${node%p7}
	easy_cid=$(cat "$SYS/$easy_disk/device/cid") || return 1
	[ "${#easy_cid}" = 32 ] || return 1
	case $easy_cid in *[!0-9a-fA-F]*) return 1 ;; esac
	easy_ro=1
	if [ "$volume_state" = mounted ] && awk -v id="$easy_mount" '
	    $1==id && ("," $6 ",") ~ /,rw,/ {found=1} END {exit !found}' "$MOUNTS"; then
		easy_ro=0
	fi
}

image_name() {
	# One property holds the basename (Android's limit is 91 bytes).
	[ "${#1}" -le 91 ] || return 1
	case $1 in ''|*[!a-zA-Z0-9._\ -]*|[!a-zA-Z0-9]*|*..*) return 1 ;; esac
	case $1 in *.[iI][sS][oO]|*.[iI][mM][gG]|*.[iI][mM][aA]|*.[vV][fF][dD]) ;; *) return 1 ;; esac
}

image_info() {
	local path info size
	image_name "$1" || return 1
	path=$easy_root/isos/$1
	[ -d "$easy_root/isos" ] && [ ! -L "$easy_root/isos" ] || return 1
	[ -f "$path" ] && [ ! -L "$path" ] || return 1
	[ "$(readlink -f "$path")" = "$path" ] || return 1
	# A mount below EASYROMS must not redirect the directory or this file.
	awk -v dir="$easy_root/isos" '$5==dir || index($5,dir "/")==1 {found=1}
	    END {exit found}' "$MOUNTS" || return 1
	[ "$(stat -c %d "$path")" = "$(stat -c %d "$easy_root")" ] || return 1
	info=$(stat -c '%d:%i:%s' "$path") || return 1
	case $info in ''|*[!0-9:]*) return 1 ;; esac
	size=${info##*:}
	# mksh's test/arithmetic can wrap at 32 bits; image sizes need wider math.
	awk -v bytes="$size" 'BEGIN {exit !(bytes>0)}' || return 1
	case $1 in
	*.[iI][mM][aA]|*.[vV][fF][dD])
		case $size in 737280|1474560|2949120) ;; *) return 1 ;; esac ;;
	esac
	printf '%s\n' "$info"
}

floppy_image() {
	case $image in *.[iI][mM][gG]|*.[iI][mM][aA]|*.[vV][fF][dD]) ;; *) return 1 ;; esac
	case ${stamp##*:} in 737280|1474560|2949120) return 0 ;; *) return 1 ;; esac
}

cd_image() {
	! floppy_image || return 1
	# The kernel caps CD media at 256*60*75-1 complete 2048-byte blocks.
	awk -v bytes="${stamp##*:}" 'BEGIN {
	    exit !(bytes>=614400 && bytes<=2359293952 && bytes%2048==0)}'
}

image_bootable() {
	local catalog
	# Prove an El Torito boot record and catalog, rather than guessing from .iso.
	catalog=$(od -An -v -tu1 -j32768 -N32768 "$1" 2>/dev/null | awk -v bytes="$2" '
	    {for(i=1;i<=NF;i++) b[n++]=$i} END {
	    for(s=0;s+2048<=n;s+=2048) {
	        if(b[s]==255) exit 1;
	        if(b[s]!=0 || b[s+1]!=67 || b[s+2]!=68 || b[s+3]!=48 || b[s+4]!=48 || b[s+5]!=49 || b[s+6]!=1) continue;
	        id=""; for(i=7;i<30;i++) id=id sprintf("%c",b[s+i]);
	        if(id!="EL TORITO SPECIFICATION") continue;
	        lba=b[s+71]+256*b[s+72]+65536*b[s+73]+16777216*b[s+74];
	        if(lba>0 && lba<2147483647 && lba*2048+2048<=bytes) {printf "%d",lba; exit 0}
	    } exit 1}') || return 1
	dd if="$1" bs=2048 skip="$catalog" count=1 2>/dev/null | od -An -v -tu1 | awk -v bytes="$2" '
	    {for(i=1;i<=NF;i++) b[n++]=$i} END {
	    if(n!=2048 || b[0]!=1 || b[30]!=85 || b[31]!=170) exit 1;
	    sum=0; for(i=0;i<32;i+=2) sum+=b[i]+256*b[i+1]; if(sum%65536) exit 1;
	    for(i=32;i+32<=n;i+=32) {
	        if(i>32 && b[i]!=144 && b[i]!=145) exit 1;
	        if(i>32) {count=b[i+2]+256*b[i+3]; i+=32} else count=1;
	        for(j=0;j<count && i+32<=n;j++) {
	            lba=b[i+8]+256*b[i+9]+65536*b[i+10]+16777216*b[i+11];
	            sectors=b[i+6]+256*b[i+7];
	            if(b[i]==136 && b[i+1]<=4 && sectors>0 && lba>0 && lba*2048+sectors*512<=bytes) exit 0;
	            i+=32;
	        } i-=32;
	    } exit 1}'
}

scan_images() {
	local path info fs
	if image_root; then
		printf 'ready\t%s\t%s\n' "$easy_cid" "$easy_ro" >"$STATE/images.tmp" || return 1
		virtual_space >"$STATE/space.tmp" || return 1
		chmod 0644 "$STATE/space.tmp" && mv -f "$STATE/space.tmp" "$STATE/space" || return 1
		for path in "$easy_root/isos/"*; do
			info=$(image_info "${path##*/}") || continue
			fs=$(virtual_probe "$path" "${info##*:}") || fs=
			printf 'file\t%s\t%s' "$info" "${path##*/}" >>"$STATE/images.tmp" || return 1
			if image_bootable "$path" "${info##*:}"; then
				printf '\t%s\tbootable' "$fs" >>"$STATE/images.tmp" || return 1
			elif [ -n "$fs" ]; then printf '\t%s' "$fs" >>"$STATE/images.tmp" || return 1; fi
			printf '\n' >>"$STATE/images.tmp" || return 1
		done
	else
		printf 'unavailable\n' >"$STATE/images.tmp" || return 1
	fi
	chmod 0644 "$STATE/images.tmp" && mv -f "$STATE/images.tmp" "$STATE/images"
}

check_image() {
	local info
	image_root || return 1
	[ "$easy_disk:$easy_cid:$easy_mount:$easy_root" = "$image_source" ] || return 1
	[ "$ro" = 1 ] || [ "$easy_ro" = 0 ] || return 1
	info=$(image_info "$image") || return 1
	[ "$info" = "$stamp" ]
}

nodes() {
	printf '%s\n' "$target"
	if [ "$target" = mmcblk2 ]; then
		printf '%s\n' mmcblk2boot0 mmcblk2boot1
	fi
	case $target in *p*) ;; *)
		for n in "$SYS/$target"p*; do
			[ -f "$n/partition" ] && printf '%s\n' "${n##*/}"
		done ;;
	esac
}

# Refuse unknown layouts. Protect every Android partition from both the real
# mount device numbers and the active fstab's resolved links, in either slot.
layout() {
	protected=' '
	system=0 data=0
	while read -r _ _ nums _ point rest; do
		case $point in /|/system|/vendor|/data|/metadata|/cache) ;; *) continue ;; esac
		for n in "$SYS"/mmcblk*p*; do
			[ "$(cat "$n/dev" 2>/dev/null)" = "$nums" ] || continue
			protect "${n##*/}" "$point"
		done
	done <"$MOUNTS"
	suffix=$(getprop ro.boot.fstab_suffix)
	case $suffix in ''|rk30board) suffix=rk30board ;; emmc|emmcsd|emmcguard) ;; *) return 1 ;; esac
	[ -r "$FSTABS/fstab.$suffix" ] || return 1
	while read -r source point rest; do
		case $source in "$DEV"/*) ;; *) continue ;; esac
		case $point in /|/system|/vendor|/data|/metadata|/cache) ;; *) continue ;; esac
		n=$(readlink -f "$source") || continue
		n=${n##*/}
		[ -f "$SYS/$n/partition" ] && protect "$n" "$point"
	done <"$FSTABS/fstab.$suffix"
	[ "$system$data" = 11 ]
}

protect() {
	case $1 in mmcblk*p[0-9]*) ;; *) return ;; esac
	protected="$protected${1%p*} "
	case $2 in /|/system) system=1 ;; /data) data=1 ;; esac
}

charging() {
	blocks=1
	for port in "$DT"/*/usb2-phy@100/otg-port; do
		[ -d "$port" ] || continue
		[ -e "$port/rockchip,host-while-charging" ] || blocks=0
		break
	done
	[ "$blocks" = 1 ] || return 1
	for supply in "$POWER"/*; do
		[ "$(cat "$supply/type" 2>/dev/null)" = Battery ] && continue
		[ "$(cat "$supply/online" 2>/dev/null)" = 1 ] && return 0
	done
	return 1
}

storage_mode() { [ "$((${functions:-1} & 1))" != 0 ]; }
has_function() { [ "$((${functions:-0} & $1))" != 0 ]; }

validate_functions() {
	functions=$(prop functions)
	# Keep old deep links/requests working; new requests always carry a mask.
	if [ -z "$functions" ]; then
		case $target in
		xinput) functions=2 ;; gamepad) functions=4 ;; keyboard) functions=24 ;;
		*) functions=1; if adb_on; then functions=33; fi ;;
		esac
	fi
	case $functions in ''|0*|*[!0-9]*|???????*) return 1 ;; esac
	identity=$("$CONTROLLER" --policy "$functions") || return 1
	if has_function 32; then adb_on || return 1; fi
	if storage_mode; then
		case $target in file|mmcblk[0-9]|mmcblk[0-9]p7) ;; *) return 1 ;; esac
	else
		case $target in none|xinput|gamepad|keyboard) ;; *) return 1 ;; esac
	fi
}

lease() {
	[ "$(prop request)" = start ] && [ "$(cat "$OTG")" = "$expected_role" ] || return 1
	! charging || return 1
	if [ "${pc_mode:-0}" = 1 ]; then [ "$(prop target)" = internet ]; return; fi
	if has_function 262144; then
		[ "$(prop flipper_tick)" != 0 ] && [ "$(prop flipper_pid)" = "$owner" ] &&
		[ "$(prop flipper_start)" = "$owner_start" ] || return 1
	fi
	if storage_mode; then
		[ "$(cat "$SYS/$disk/device/cid" 2>/dev/null)" = "$cid" ] || return 1
	fi
	[ "$target" != file ] || check_image || return 1
	[ "$(awk '{print $22}' "/proc/$owner/stat" 2>/dev/null)" = "$owner_start" ]
}

validate() {
	expected_role=$(cat "$OTG") || return 1
	case $expected_role in host|peripheral|otg) ;; *) return 1 ;; esac
	target=$(prop target) cid=$(prop cid) ro=$(prop ro) owner=$(prop owner)
	case $target in none|xinput|gamepad|keyboard|file|mmcblk[0-9]|mmcblk[0-9]p7) ;; *) return 1 ;; esac
	case $ro in 0|1) ;; *) return 1 ;; esac
	case $owner in ''|*[!0-9]*) return 1 ;; esac
	owner_start=$(awk '{print $22}' "/proc/$owner/stat") || return 1
	[ -n "$owner_start" ] || return 1
	validate_functions || return 1
	if ! storage_mode; then
		cdrom=0
		lease
		return $?
	fi
	if [ "$target" = file ]; then
		image=$(prop image) stamp=$(prop stamp) cdrom=$(prop cdrom)
		case $cdrom in 0) ;; 1) ro=1 ;; *) return 1 ;; esac
		image_root || return 1
		disk=$easy_disk forced=0
		[ "$cid" = "$easy_cid" ] || return 1
		image_source=$easy_disk:$easy_cid:$easy_mount:$easy_root
		[ "$cdrom" != 1 ] || cd_image || return 1
		lease
		return $?
	fi
	cdrom=0
	disk=${target%p7}
	block_node "$target" || return 1
	[ "$(cat "$SYS/$disk/device/cid")" = "$cid" ] || return 1
	[ "${#cid}" = 32 ] || return 1
	case $cid in *[!0-9a-fA-F]*) return 1 ;; esac
	layout || return 1
	forced=0
	case $disk in
	mmcblk2)
		[ -e "$SYS/$disk/andr36oid_unlock" ] || return 1
		[ "$target" = "$disk" ] || return 1
		block_node "${disk}boot0" && block_node "${disk}boot1" || return 1
		case $protected in *" $disk "*) forced=1; ro=1 ;; esac
		;;
	*)
		path=$(readlink -f "$SYS/$disk") || return 1
		case $path in */ff370000.dwmmc/*|*/ff380000.dwmmc/*) ;; *) return 1 ;; esac
		case $protected in *" $disk "*)
			[ "$target" = "${disk}p7" ] || return 1
			[ "$(getprop sys.andr36oid.easyroms.ready)" = 1 ] || return 1
			[ "$(getprop sys.andr36oid.easyroms.dev)" = "$target" ] || return 1
			[ "$(cat "$SYS/$target/partition")" = 7 ] || return 1
			partname=$(sed -n 's/^PARTNAME=//p' "$SYS/$target/uevent")
			case $partname in ''|EASYROMS) ;; *) return 1 ;; esac
			;;
		*) [ "$target" = "$disk" ] || return 1 ;;
		esac
		;;
	esac
	# Private volumes are never lent, even if they are currently unmounted.
	sm list-volumes all >"$STATE/volumes" || return 1
	for n in $(nodes); do
		partname=$(sed -n 's/^PARTNAME=//p' "$SYS/$n/uevent" 2>/dev/null)
		if [ "$disk" != mmcblk2 ]; then
			case $partname in android_expand|android_meta) return 1 ;; esac
		fi
		if [ "$disk" != mmcblk2 ] && [ "$target" = "$disk" ]; then
			case $partname in system|vendor|userdata) return 1 ;; esac
		fi
		nums=$(cat "$SYS/$n/dev") || return 1
		id=private:$(printf '%s' "$nums" | tr : ,)
		awk -v id="$id" '$1==id { found=1 } END { exit !found }' "$STATE/volumes" && return 1
		for holder in "$SYS/$n/holders"/*; do
			[ ! -e "$holder" ] || [ "$forced" = 1 ] || return 1
		done
	done
	lease
}

mounted() {
	storage_mode || return 1
	[ "$target" != file ] || return 1
	for n in $(nodes); do
		nums=$(cat "$SYS/$n/dev") || return 0
		awk -v dev="$nums" -v forced="$forced" '
		$3==dev {
			if (forced==1 && ($5=="/" || $5=="/system" || $5=="/vendor" ||
			    $5=="/data" || $5=="/metadata" || $5=="/cache")) next
			found=1
		} END { exit !found }' "$MOUNTS" && return 0
	done
	return 1
}

release_storage() {
	storage_mode || return 0
	[ "$target" != file ] || { check_image && lease; return $?; }
	for n in $(nodes); do
		nums=$(cat "$SYS/$n/dev") || return 1
		id=public:$(printf '%s' "$nums" | tr : ,)
		if awk -v id="$id" '$1==id && ($2=="mounted" || $2=="mounted_ro" || $2=="checking") { found=1 }
		    END { exit !found }' "$STATE/volumes"; then
			# Journal first: an interrupted unmount must still be restored.
			printf '%s\n' "$id" >>"$STATE/restore"
			sm unmount "$id" || return 1
		fi
	done
	i=0
	while mounted; do
		lease || return 1
		i=$((i + 1)); [ "$i" -lt 50 ] || return 1
		sleep 0.2
	done
	lease
}

adb_on() {
	case ,$(getprop persist.sys.usb.config), in *,adb,*) return 0 ;; *) return 1 ;; esac
}

# configfs returns ENODEV for "none" when no driver is bound already.
unbind_udc() {
	bound=$(cat "$G/UDC") || return 1
	case $bound in ''|none) [ "${1:-}" = retry ] || return 0 ;; esac
	put "$G/UDC" none && return 0
	bound=$(cat "$G/UDC") || return 1
	case $bound in ''|none) return 0 ;; *) return 1 ;; esac
}

bind_udc() {
	# Recheck the mount and file identity immediately before every bind.
	[ "$target" != file ] || check_image || return 1
	udc=$(getprop sys.usb.controller)
	[ -n "$udc" ] || return 1
	[ "$(cat "$G/UDC")" != "$udc" ] || return 0
	attempt=0
	while [ "$attempt" -lt 20 ]; do
		lease || return 1
		attempt=$((attempt + 1))
		log_step "bind_udc: attempt $attempt"
		if put "$G/UDC" "$udc" && [ "$(cat "$G/UDC")" = "$udc" ]; then
			return 0
		fi
		log_step "bind_udc: attempt $attempt failed"
		if [ "$attempt" = 10 ]; then
			# Mirror Android's none -> functions transition, with time to settle.
			step unbind_udc retry || return 1
		fi
		sleep 0.2
	done
	return 1
}

bind_drive() {
	[ "$(prop ready)" = 1 ] || { fail controller_ready; return 1; }
	if has_function 32; then
		# A debugging setting change needs a fresh, differently identified session.
		adb_on || return 1
		setprop ctl.start adbd
		ready=0
		while [ "$(getprop sys.usb.ffs.ready)" != 1 ]; do
			lease || return 1
			ready=$((ready + 1)); [ "$ready" -lt 50 ] || { fail adb_ready; return 1; }
			sleep 0.1
		done
		if [ ! -L "$G/configs/b.1/f6" ]; then
			ln -s "$G/functions/ffs.adb" "$G/configs/b.1/f6" || return 1
		fi
	fi
	bind_udc || { fail bind_udc; return 1; }
}

# Controller functions use the same gate, role, bind retries and recovery journal.
save_controller() {
	for attr in idVendor bcdUSB bcdDevice bDeviceClass bDeviceSubClass bDeviceProtocol \
	    strings/0x409/product strings/0x409/manufacturer strings/0x409/serialnumber \
	    configs/b.1/strings/0x409/configuration configs/b.1/MaxPower \
	    configs/b.1/bmAttributes os_desc/b_vendor_code os_desc/qw_sign \
	    webusb/use webusb/bcdVersion webusb/bVendorCode webusb/landingPage; do
		key=$(printf '%s' "$attr" | tr / _)
		cat "$G/$attr" >"$STATE/controller-$key" || return 1
	done
	getprop init.svc.joyMouse >"$STATE/controller-joymouse" || return 1
	touch "$STATE/controller"
}

restore_controller() {
	for attr in idVendor bcdUSB bcdDevice bDeviceClass bDeviceSubClass bDeviceProtocol \
	    strings/0x409/product strings/0x409/manufacturer strings/0x409/serialnumber \
	    configs/b.1/strings/0x409/configuration configs/b.1/MaxPower \
	    configs/b.1/bmAttributes os_desc/b_vendor_code os_desc/qw_sign \
	    webusb/use webusb/bcdVersion webusb/bVendorCode webusb/landingPage; do
		key=$(printf '%s' "$attr" | tr / _)
		put "$G/$attr" "$(cat "$STATE/controller-$key")" || return 1
	done
	case $(cat "$STATE/controller-joymouse") in
	running|restarting) setprop ctl.start joyMouse || return 1 ;;
	esac
}

controller_daemon() {
	setprop "$P.ready" 0 || return 1
	setprop "$P.helper" "$$" || return 1
	setprop "$P.helper_start" "$(awk '{print $22}' /proc/$$/stat)" || return 1
	setprop "$P.owner_start" "$owner_start" || return 1
	if has_function 262144; then
		[ "$(getprop init.svc.andr36oid-controller)" = running ] || return 1
		setprop "$P.flipper_mount" 1 || return 1
	else
		setprop ctl.start andr36oid-controller || return 1
	fi
	i=0
	while [ "$(prop ready)" != 1 ]; do
		lease || return 1
		i=$((i + 1)); [ "$i" -lt 50 ] || return 1
		sleep 0.1
	done
}

configure_controller() {
	setprop ctl.stop joyMouse || return 1
	i=0
	while :; do
		case $(getprop init.svc.joyMouse) in stopped|'') break ;; esac
		i=$((i + 1)); [ "$i" -lt 50 ] || return 1
		sleep 0.1
	done
	identity=$("$CONTROLLER" --policy "$functions") || return 1
	vid=${identity% *} pid=${identity#* }
	case $vid:$pid in 0x[0-9a-f][0-9a-f][0-9a-f][0-9a-f]:0x[0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;; *) return 1 ;; esac
	put "$G/idVendor" "$vid" || return 1
	put "$G/idProduct" "$pid" || return 1
	# Separate single-interface functions need no IAD; Windows uses usbccgp.
	put "$G/bDeviceClass" 0 || return 1
	put "$G/bDeviceSubClass" 0 || return 1
	put "$G/bDeviceProtocol" 0 || return 1
	put "$G/strings/0x409/manufacturer" andr36oid || return 1
	put "$G/configs/b.1/MaxPower" 2 || return 1
	put "$G/configs/b.1/bmAttributes" 0xc0 || return 1
	put "$G/configs/b.1/strings/0x409/configuration" "andr36oid $functions" || return 1
	put "$G/webusb/use" 0 || return 1
	if [ "$(prop webusb)" != 0 ]; then
		put "$G/bcdUSB" 0x0210 || return 1
		put "$G/webusb/bcdVersion" 0x0100 || return 1
		# MS OS descriptors use 0x01; WebUSB requests belong to the device.
		put "$G/webusb/bVendorCode" 0x30 || return 1
		put "$G/webusb/landingPage" "$WEBUSB_URL" || return 1
		put "$G/webusb/use" 1 || return 1
	fi
	put "$G/os_desc/use" 0 || return 1
	put "$G/strings/0x409/product" 'andr36oid USB Device' || return 1
	if has_function 2; then
		put "$G/strings/0x409/product" 'andr36oid XInput Device' || return 1
		put "$G/os_desc/use" 1 || return 1
		put "$G/os_desc/qw_sign" MSFT100 || return 1
		put "$G/os_desc/b_vendor_code" 0x1 || return 1
	fi
	if has_function 262144; then
		mkfun "$G/functions/ffs.flipper" || return 1
		mount -t functionfs -o uid=0,gid=0,rmode=0700,fmode=0600 flipper "$FLIPPER_FFS" || return 1
		put "$G/idVendor" "$(cat "$STATE/flipper-vid")" || return 1
		put "$G/idProduct" "$(cat "$STATE/flipper-pid")" || return 1
		put "$G/bcdDevice" "$(cat "$STATE/flipper-release")" || return 1
		put "$G/bcdUSB" 0x0200 || return 1
		put "$G/bDeviceClass" 0xef || return 1
		put "$G/bDeviceSubClass" 2 || return 1
		put "$G/bDeviceProtocol" 1 || return 1
		put "$G/strings/0x409/manufacturer" "$(cat "$STATE/flipper-manufacturer")" || return 1
		put "$G/strings/0x409/product" "$(cat "$STATE/flipper-product")" || return 1
		put "$G/strings/0x409/serialnumber" "$(cat "$STATE/flipper-serial")" || return 1
		put "$G/configs/b.1/strings/0x409/configuration" "$(cat "$STATE/flipper-configuration")" || return 1
		put "$G/configs/b.1/MaxPower" 250 || return 1
	fi
	if has_function 94210; then
		mkfun "$G/functions/ffs.xinput" || return 1
		mount -t functionfs -o uid=0,gid=0,rmode=0700,fmode=0600 xinput "$FFS" || return 1
	fi
	if has_function 4; then configure_hid andr36oid gamepad 0 0 11 3 || return 1; fi
	if has_function 8; then configure_hid keyboard keyboard 1 1 8 4 || return 1; fi
	if has_function 16; then configure_hid mouse mouse 1 2 4 5 || return 1; fi
	if has_function 64; then configure_hid media media 0 0 9 7 || return 1; fi
	if has_function 128; then
		put "$G/strings/0x409/product" 'POKKEN CONTROLLER' || return 1
		configure_hid andr36oid switch 0 0 64 8 0 || return 1
	fi
	if has_function 65536; then put "$G/strings/0x409/product" 'Wireless Controller' || return 1; fi
	if has_function 4096; then put "$G/strings/0x409/product" 'PLAYSTATION(R)3 Controller' || return 1; fi
	if has_function 8192; then put "$G/strings/0x409/product" WUP-028 || return 1; fi
	if has_function 16384; then put "$G/bDeviceClass" 0x58 || return 1; fi
	if has_function 256; then
		mkfun "$G/functions/midi.pads" || return 1
		put "$G/functions/midi.pads/id" ar36midi || return 1
		put "$G/functions/midi.pads/in_ports" 1 || return 1
		put "$G/functions/midi.pads/out_ports" 1 || return 1
		ln -s "$G/functions/midi.pads" "$G/configs/b.1/f9" || return 1
	fi
	if has_function 512; then
		mkfun "$G/functions/acm.echo" || return 1
		ln -s "$G/functions/acm.echo" "$G/configs/b.1/f10" || return 1
	fi
	if has_function 1024; then
		mkfun "$G/functions/uac2.speaker" || return 1
		# USB OUT -> gadget capture; optional USB IN uses gadget playback. The soundboard
		# (131072) and audio-in (524288) modes both add the USB IN / gadget playback stream
		# the host records as a microphone; they reuse this one uac2 node so teardown stays
		# the single known path. The source differs (pad mixer vs RK817 ADC, in the daemon).
		put "$G/functions/uac2.speaker/p_chmask" 0 || return 1
		if has_function 131072 || has_function 524288; then
			put "$G/functions/uac2.speaker/p_chmask" 3 || return 1
			put "$G/functions/uac2.speaker/p_srate" 48000 || return 1
			put "$G/functions/uac2.speaker/p_ssize" 2 || return 1
		fi
		put "$G/functions/uac2.speaker/c_chmask" 3 || return 1
		put "$G/functions/uac2.speaker/c_srate" 48000 || return 1
		put "$G/functions/uac2.speaker/c_ssize" 2 || return 1
		ln -s "$G/functions/uac2.speaker" "$G/configs/b.1/f11" || return 1
	fi
	if has_function 2048; then
		mkfun "$G/functions/ncm.link" || return 1
		# ifname is a read-only configfs attr in this kernel (u_ether_configfs.h
		# CONFIGFS_ATTR_RO): writing it fails and aborts the session. The kernel
		# name (usb0/ncm0) does not match EthernetService's eth\d regex, so the
		# bring-up path just reads the assigned name back instead.
		put "$G/functions/ncm.link/dev_addr" 02:36:00:00:00:01 || return 1
		put "$G/functions/ncm.link/host_addr" 02:36:00:00:00:02 || return 1
		ln -s "$G/functions/ncm.link" "$G/configs/b.1/f12" || return 1
	fi
	if has_function 32768; then
		mkfun "$G/functions/rndis.link" || return 1
		# ifname is read-only (see ncm.link above); read it back after bind.
		put "$G/functions/rndis.link/dev_addr" 02:36:00:00:00:01 || return 1
		put "$G/functions/rndis.link/host_addr" 02:36:00:00:00:02 || return 1
		put "$G/functions/rndis.link/os_desc/interface.rndis/compatible_id" RNDIS || return 1
		put "$G/functions/rndis.link/os_desc/interface.rndis/sub_compatible_id" 5162001 || return 1
		put "$G/os_desc/use" 1 || return 1
		put "$G/os_desc/qw_sign" MSFT100 || return 1
		put "$G/os_desc/b_vendor_code" 0x1 || return 1
		ln -s "$G/functions/rndis.link" "$G/configs/b.1/f13" || return 1
	fi
	if ! has_function 32; then setprop ctl.stop adbd || return 1; fi
	setprop "$P.companion" 0 || return 1
	setprop "$P.change" '' || return 1
	setprop "$P.active_functions" "$functions" || return 1
	setprop "$P.screen" on || return 1
	setprop "$P.screen_request" on || return 1
	setprop "$P.hint_ready" 0 || return 1
	setprop "$P.type_root" "" || return 1
	if has_function 131080 && image_root; then setprop "$P.type_root" "$easy_root" || return 1; fi
	step controller_daemon || return 1
	if has_function 262144; then ln -s "$G/functions/ffs.flipper" "$G/configs/b.1/f14" || return 1; fi
	if has_function 94210; then ln -s "$G/functions/ffs.xinput" "$G/configs/b.1/f2" || return 1; fi
}

configure_hid() {
	local function=$G/functions/hid.$1
	mkfun "$function" || return 1
	put "$function/subclass" "$3" || return 1
	put "$function/protocol" "$4" || return 1
	# LED output arrives over ep0, leaving all OUT endpoints for bulk/FunctionFS.
	put "$function/no_out_endpoint" "${7:-1}" || return 1
	put "$function/report_length" "$5" || return 1
	"$CONTROLLER" --descriptor "$2" >"$function/report_desc" || return 1
	ln -s "$function" "$G/configs/b.1/f$6" || return 1
}

remove_links() {
	rm -f "$G/configs/b.1/f1" "$G/configs/b.1/f2" "$G/configs/b.1/f3" \
		"$G/configs/b.1/f4" "$G/configs/b.1/f5" "$G/configs/b.1/f6" \
		"$G/configs/b.1/f7" "$G/configs/b.1/f8" "$G/configs/b.1/f9" \
		"$G/configs/b.1/f10" "$G/configs/b.1/f11" "$G/configs/b.1/f12" "$G/configs/b.1/f13" "$G/configs/b.1/f14"
}

save_backlight() {
	local path name
	for path in "${USB_DRIVE_BACKLIGHT:-/sys/class/backlight}"/*/brightness; do
		[ -f "$path" ] || continue
		name=${path%/brightness} name=${name##*/}
		cat "$path" >"$STATE/level-backlight-$name" || return 1
	done
}

restore_backlight() {
	local journal name level prefix
	# Restore a dark session first, then the level from before its window dimmed.
	for prefix in backlight level-backlight; do
		for journal in "$STATE/$prefix-"*; do
			[ -f "$journal" ] || continue
			name=${journal##*/} name=${name#"$prefix-"}
			case $name in ''|*[!a-zA-Z0-9_.-]*) return 1 ;; esac
			level=$(cat "$journal") || return 1
			case $level in ''|*[!0-9]*) return 1 ;; esac
			put "${USB_DRIVE_BACKLIGHT:-/sys/class/backlight}/$name/brightness" "$level" || return 1
			rm -f "$journal" || return 1
		done
	done
	setprop "$P.hint_ready" 0
	setprop "$P.screen" on
}

close_controller() {
	local function n close_ok=1
	# Before the gate is owned, Android still owns its links and binding.
	if [ ! -e "$STATE/owned" ]; then
		restore_controller || return 1
		rm -f "$STATE/controller"
		return 0
	fi
	setprop ctl.stop andr36oid-controller || return 1
	i=0
	while :; do
		case $(getprop init.svc.andr36oid-controller) in stopped|'') break ;; esac
		i=$((i + 1)); [ "$i" -lt 50 ] || return 1
		sleep 0.1
	done
	setprop "$P.ready" 0 || return 1
	unbind_udc || return 1
	remove_links || return 1
	if awk -v path="$FFS" '$5==path {found=1} END {exit !found}' "$MOUNTS"; then
		umount "$FFS" || return 1
	fi
	if awk -v path="$FLIPPER_FFS" '$5==path {found=1} END {exit !found}' "$MOUNTS"; then
		umount "$FLIPPER_FFS" || return 1
	fi
	setprop "$P.flipper_mount" 0 || return 1
	for function in ncm.link rndis.link; do
		if [ -d "$G/functions/$function" ]; then
			ndc network interface remove local "$(cat "$G/functions/$function/ifname")" >/dev/null 2>&1 || :
		fi
	done
	# Best effort, like clear_stale_functions: a function whose kernel resource is
	# still freeing (uac2's ALSA card, an ncm/rndis netdev) can refuse to rmdir with
	# EBUSY for a moment. Retry briefly, then retain the recovery journal.
	# cleanup returns USB/adb to Android even when this close reports failure.
	for function in ffs.flipper ffs.xinput hid.andr36oid hid.keyboard hid.mouse hid.media midi.pads acm.echo uac2.speaker ncm.link rndis.link; do
		[ -d "$G/functions/$function" ] || continue
		n=0
		while [ -d "$G/functions/$function" ] && [ "$n" -lt 20 ]; do
			rmdir "$G/functions/$function" 2>/dev/null && break
			sleep 0.1; n=$((n + 1))
		done
		[ ! -d "$G/functions/$function" ] || close_ok=0
	done
	# midi.pads' card frees asynchronously; make sure it is gone before returning so
	# the next configure can recreate midi.pads without racing it.
	wait_midi_clear
	[ "$close_ok" = 1 ]
}

gate_android() {
	# 2 suspends both the configfs=1 and legacy configfs=0 init actions.
	# The acknowledgement drains queued Android actions before we touch g1.
	cat "$G/idProduct" >"$STATE/product" || return 1
	cat "$G/os_desc/use" >"$STATE/os_desc" || return 1
	put "$STATE/role" "$expected_role" || return 1
	touch "$STATE/owned" || return 1
	setprop "$P.gated" 0 || return 1
	setprop sys.usb.configfs 2 || return 1
	i=0
	while [ "$(prop gated)" != 1 ]; do
		lease || return 1
		i=$((i + 1)); [ "$i" -lt 50 ] || return 1
		sleep 0.1
	done
}

device_role() {
	# Let the previous gadget finish disconnecting before the phy changes roles.
	sleep 0.2
	lease || return 1
	put "$OTG" peripheral || return 1
	expected_role=peripheral
	# The phy readback changes before dwc2's role work has finished.
	log_step "device_role: settling"
	sleep 0.5
	lease
}

start_drive() {
	status preparing
	step validate || return 1
	setprop "$P.controller" 1 || return 1
	step save_controller || return 1
	step save_backlight || return 1
	step gate_android || return 1
	step release_storage || return 1
	step unbind_udc || return 1
	step configure_drive || return 1
	step device_role || return 1
	step bind_drive || return 1
	setprop "$P.stage" sharing
	status sharing
}

configure_drive() {
	remove_links || return 1
	clear_stale_functions
	if storage_mode; then configure_storage || return 1; fi
	configure_controller
}

configure_storage() {
	touch "$STATE/storage" || return 1
	mkfun "$F" || return 1
	luns=$target
	if [ "$disk" = mmcblk2 ]; then
		luns="mmcblk2 mmcblk2boot0 mmcblk2boot1"
		if [ "$ro" = 0 ]; then
			put "$SYS/mmcblk2/andr36oid_unlock" "unlock $cid" || return 1
			[ "$(cat "$SYS/mmcblk2/andr36oid_unlock")" = unlocked ] || return 1
			put "$SYS/mmcblk2boot0/force_ro" 0 || return 1
			put "$SYS/mmcblk2boot1/force_ro" 0 || return 1
		fi
	fi
	i=0
	if [ "$target" = file ]; then
		check_image || return 1
		put "$F/lun.0/removable" 1 || return 1
		put "$F/lun.0/cdrom" "$cdrom" || return 1
		put "$F/lun.0/ro" "$ro" || return 1
		check_image || return 1
		put "$F/lun.0/file" "$easy_root/isos/$image" || return 1
		ln -s "$F" "$G/configs/b.1/f1" || return 1
		return 0
	fi
	lease && ! mounted || return 1
	for n in $luns; do
		[ "$i" = 0 ] || mkdir "$F/lun.$i" || return 1
		put "$F/lun.$i/removable" 1 || return 1
		put "$F/lun.$i/ro" "$ro" || return 1
		open_storage "$F/lun.$i/file" "$DEV/$n" || return 1
		i=$((i + 1))
	done
	lease && ! mounted || return 1
	case $target in *p*) ;; *)
		[ "$forced" = 1 ] || put "$STATE/rescan" "$target" || return 1 ;;
	esac
	ln -s "$F" "$G/configs/b.1/f1" || return 1
}

open_storage() {
	local tries
	tries=0
	while :; do
		lease && ! mounted || return 1
		if put "$1" "$2"; then return 0; fi
		tries=$((tries + 1))
		[ "$tries" -lt 10 ] || return 1
		# vold can finish unmounting before its last block-device reference closes.
		sleep 0.2
	done
}

close_drive() {
	if [ -e "$STATE/controller" ]; then close_controller || return 1; fi
	# Do not hand anything back until the LUNs have closed their backing files.
	if [ -e "$STATE/owned" ] || [ -d "$F" ]; then
		unbind_udc normal || return 1
		remove_links || return 1
		for lun in "$F"/lun.*; do
			[ ! -d "$lun" ] || put "$lun/file" '' || return 1
		done
		for lun in "$F/lun.2" "$F/lun.1"; do
			[ ! -d "$lun" ] || rmdir "$lun" || return 1
		done
		[ ! -d "$F" ] || rmdir "$F" || return 1
	fi
	return 0
}

relock_emmc() {
	locked=1
	if [ -e "$SYS/mmcblk2/andr36oid_unlock" ]; then
		put "$SYS/mmcblk2/andr36oid_unlock" lock || locked=0
		for boot in 0 1; do
			[ ! -e "$SYS/mmcblk2boot$boot/force_ro" ] ||
				put "$SYS/mmcblk2boot$boot/force_ro" 1 || locked=0
		done
	fi
	[ "$locked" = 1 ]
}

restore_android() {
	restored=1
	if [ -f "$STATE/role" ]; then
		role=$(cat "$STATE/role")
		# A charger or a manual switch to host wins over the saved role.
		if [ "$(cat "$OTG")" = peripheral ] && [ "$role" != peripheral ]; then
			case $role in host|otg) put "$OTG" "$role" || restored=0 ;; *) restored=0 ;; esac
		fi
	fi
	if [ -e "$STATE/controller" ]; then
		step restore_controller || restored=0
	fi
	put "$G/idProduct" "$(cat "$STATE/product")" || restored=0
	put "$G/os_desc/use" "$(cat "$STATE/os_desc")" || restored=0
	# Force a fresh Android none -> functions setup, even if its config is unchanged.
	config=$(getprop sys.usb.config)
	setprop sys.usb.config none || restored=0
	setprop sys.usb.configfs 1 || restored=0
	setprop sys.usb.config "$config" || restored=0
	setprop "$P.gated" 0 || restored=0
	[ "$restored" = 1 ] || return 1
	# These files are the recovery journal, not the live configfs gate. Android
	# is already restored above; retain them until every guest function closes.
	if [ "${1:-1}" = 1 ]; then
		rm -f "$STATE/owned" "$STATE/role" "$STATE/controller"
	fi
}

restore_storage() {
	# Re-read a changed partition table before remounting any old volume.
	if [ -f "$STATE/rescan" ]; then
		n=$(cat "$STATE/rescan")
		blockdev --rereadpt "$DEV/$n" || log_step "restore_storage: rescan failed for $n"
		rm -f "$STATE/rescan"
	fi
	if [ -f "$STATE/restore" ]; then
		while read -r id; do
			# The old volume might no longer exist after repartitioning.
			sm mount "$id" || log_step "restore_storage: mount failed for $id"
		done <"$STATE/restore"
		rm -f "$STATE/restore"
	fi
}

# A failed close has already returned USB/adb to Android. Drain its configfs
# actions again before retrying guest cleanup, without overwriting saved state.
regate_android() {
	setprop "$P.gated" 0 || return 1
	setprop sys.usb.configfs 2 || return 1
	local i=0
	while [ "$(prop gated)" != 1 ]; do
		i=$((i + 1)); [ "$i" -lt 50 ] || return 1
		sleep 0.1
	done
}

cleanup() {
	status stopping
	setprop "$P.routing" ''
	setprop "$P.active_functions" 0
	closed=1 cleanup_ok=1
	if [ -e "$STATE/owned" ] && [ "$(getprop sys.usb.configfs)" != 2 ]; then
		step regate_android || closed=0
	fi
	if [ "$closed" = 1 ]; then step close_drive || closed=0; fi
	step restore_backlight || cleanup_ok=0
	# Flush accepted writes before relocking, even after a failed detach.
	if [ -d "$F" ] || [ -f "$STATE/storage" ]; then step sync || cleanup_ok=0; fi
	step relock_emmc || cleanup_ok=0
	# Re-attach Android's own USB config no matter what close_drive did: this is the
	# step that rebinds the UDC and brings data/adb/MTP back. Skipping it (e.g. a
	# controller/audio function that was slow to free made close_drive return
	# non-zero) is what left USB dead until a reboot.
	if [ -e "$STATE/owned" ]; then
		step restore_android "$closed" || cleanup_ok=0
	fi
	# Keep the recovery journal if backing files/functions might still be open
	# after a failed detach, so the next boot can recover them.
	[ "$closed" = 1 ] || return 1
	step restore_storage || cleanup_ok=0
	rm -f "$STATE/storage"
	[ "$cleanup_ok" = 1 ]
}

prepare_state() {
	umask 022
	mkdir -p "$STATE" || return 1
	chmod 0755 "$STATE"
	boot_id=$(cat "$BOOT_ID") || return 1
	if [ "$(cat "$STATE/boot_id" 2>/dev/null)" != "$boot_id" ]; then
		rm -f "$STATE/pc/owned"
		# A full restart has fresh configfs and vold; never replay old disk IDs.
		rm -f "$STATE/owned" "$STATE/restore" "$STATE/rescan" "$STATE/product" "$STATE/os_desc" "$STATE/role" "$STATE/controller" "$STATE/storage" "$STATE"/controller-* "$STATE"/backlight-* "$STATE"/level-backlight-*
	fi
	put "$STATE/boot_id" "$boot_id"
}

finish_request() {
    if [ "$(getprop sys.andr36oid.subsystem.prestage_block)" = usb ]; then
        setprop sys.andr36oid.subsystem.prestage_block 0
    fi
	setprop "$P.request" stop
	if [ -n "$(prop error)" ]; then
		error=$(prop error)
		result=error
	fi
	cleanup || result=error
	[ -e "$STATE/controller" ] || setprop "$P.controller" 0
	if [ "$result" = error ]; then
		[ -n "$error" ] || fail session
	else
		setprop "$P.error" ''
	fi
	status "$result"
	exec 7>&-
}

change_disc() {
	local old_image old_stamp candidate token
	[ "$(prop change)" = start ] || return 0
	setprop "$P.change" error
	[ "$target" = file ] && [ "$ro" = 1 ] && [ "$(cat "$F/lun.0/removable")" = 1 ] || return 0
	lease || return 1
	old_image=$image old_stamp=$stamp
	candidate=$(prop next_image) token=$(prop next_stamp)
	image=$candidate stamp=$token
	if ! check_image || { [ "$cdrom" = 1 ] && ! cd_image; }; then
		image=$old_image stamp=$old_stamp
		return 0
	fi
	# Force a media change even if the host has locked the tray.
	if [ -e "$F/lun.0/forced_eject" ]; then
		put "$F/lun.0/forced_eject" 1 || { image=$old_image stamp=$old_stamp; return 1; }
	else
		put "$F/lun.0/file" '' || { image=$old_image stamp=$old_stamp; return 1; }
	fi
	sleep 0.2
	if ! check_image || ! put "$F/lun.0/file" "$easy_root/isos/$image"; then
		image=$old_image stamp=$old_stamp
		if check_image; then put "$F/lun.0/file" "$easy_root/isos/$image" || return 1; fi
		return 0
	fi
	setprop "$P.image" "$image"
	setprop "$P.stamp" "$stamp"
	setprop "$P.name" "$image"
	setprop "$P.change" 'done'
}

# The PC supplies DHCP. Keep this single-function gadget outside the drive
# lease: the subsystem needs the storage lock and can stop the Android UI.
pc_protocol() {
	case $1 in
	2048) protocol=ncm ;;
	32768) protocol=rndis ;;
	*) return 1 ;;
	esac
}

pc_admit() {
	[ "$(prop request)" = start ] && [ "$(prop target)" = internet ] || return 1
	pc_protocol "$(prop functions)" || return 1
	[ "$(getprop sys.usb.configfs)" = 1 ] && ! charging || return 1
	for marker in owned restore controller storage virtual pc/owned; do
		[ ! -e "$STATE/$marker" ] || return 1
	done
	[ ! -d "$F" ] || return 1
	expected_role=$(cat "$OTG") || return 1
	case $expected_role in host|peripheral|otg) ;; *) return 1 ;; esac
}

pc_configure() {
	local dir="$G/functions/$protocol.pc"
	mkfun "$dir" || return 1
	# Set the name before linking. usb36N matches EthernetTracker and avoids
	# both tethering downstream names and the usual USB Ethernet dongle names.
	put "$dir/ifname" 'usb36%d' || return 1
	put "$dir/dev_addr" 02:36:00:00:01:01 || return 1
	put "$dir/host_addr" 02:36:00:00:01:02 || return 1
	if [ "$protocol" = rndis ]; then
		put "$G/idProduct" 0xd442 || return 1
		put "$dir/os_desc/interface.rndis/compatible_id" RNDIS || return 1
		put "$dir/os_desc/interface.rndis/sub_compatible_id" 5162001 || return 1
		put "$G/os_desc/use" 1 || return 1
	else
		put "$G/idProduct" 0xd441 || return 1
		put "$G/os_desc/use" 0 || return 1
	fi
	ln -s "$dir" "$G/configs/b.1/f1"
}

pc_close() {
	local dir tries clean=1
	setprop "$P.pc_iface" ''
	if [ -e "$STATE/owned" ]; then
		[ "$(getprop sys.usb.configfs)" = 2 ] && [ "$(prop gated)" = 1 ] || regate_android || return 1
		unbind_udc && remove_links || return 1
		for dir in "$G/functions/ncm.pc" "$G/functions/rndis.pc"; do
			tries=0
			while [ -d "$dir" ] && ! rmdir "$dir"; do
				tries=$((tries+1))
				if [ "$tries" -ge 20 ]; then clean=0; break; fi
				sleep 0.1
			done
		done
		restore_android "$clean" && [ "$clean" = 1 ] || return 1
	fi
	setprop "$P.controller" 0
}

pc_finish() {
	status stopping
	setprop "$P.request" stop
	step pc_close || result=error
	status "$result"
}

pc_run() {
	local iface
	step gate_android && step unbind_udc && step remove_links &&
		step pc_configure && step device_role && step bind_udc || return 1
	iface=$(cat "$G/functions/$protocol.pc/ifname") || return 1
	case ${iface#usb36} in ''|*[!0-9]*) return 1 ;; esac
	[ "$iface" != "${iface#usb36}" ] || return 1
	setprop "$P.pc_iface" "$iface" || return 1
	status sharing
	"$CONTROLLER" --pc-watch &
	local watcher=$! seen=0 ticks=0
	while lease && [ "$(getprop sys.usb.configfs)" = 2 ]; do
		if ! kill -0 "$watcher" 2>/dev/null; then wait "$watcher"; return $?; fi
		case $(cat /sys/class/android_usb/android0/state) in
		CONNECTED|CONFIGURED) seen=1; ticks=0 ;;
		DISCONNECTED) if [ "$seen" = 1 ]; then
			ticks=$((ticks+1))
			[ "$ticks" -lt 8 ] || break
		fi ;;
		esac
		sleep 0.25
	done
	setprop "$P.request" stop
	wait "$watcher"
}

pc_request() {
	local target=internet pc_mode=1 result=idle protocol expected_role owner
	status preparing
	setprop "$P.error" ''
	owner=$(prop owner)
	case $owner in ''|*[!0-9]*) owner=0 ;; esac
	if ! pc_admit || [ ! -r "/proc/$owner/stat" ] || ! mkdir -p "$STATE/pc"; then
		fail pc_admit || true
		setprop "$P.request" stop
		status error
		return
	fi
	local STATE="$STATE/pc"
	: >"$STATE/session.log"
	trap 'pc_finish; exit 0' HUP INT TERM
	if ! setprop "$P.controller" 1 || ! step pc_run; then
		[ "$(prop request)" = start ] && result=error
	fi
	pc_finish
	trap 'virtual_abort; result=idle; finish_request; setprop "$P.vactive" 0; exit 0' HUP INT TERM
}

pc_recover() {
	local STATE="$STATE/pc" result=idle
	pc_finish
}

handle_request() {
    error=
    setprop "$P.detail" ''
    setprop "$P.vdetail" ''
    if [ "$(prop target)" = internet ]; then pc_request; return; fi
    # Do this before taking the shared lock; the broker takes that same lock.
    if [ "$(getprop sys.andr36oid.subsystem.prestaged)" = 1 ]; then
        setprop sys.andr36oid.subsystem.prestage_block usb
        if ! "${USB_DRIVE_SUBSYSTEM_BROKER:-/system/etc/andr36oid-subsystem.sh}" unstage ||
           [ "$(getprop sys.andr36oid.subsystem.prestaged)" = 1 ]; then
            fail storage_busy; setprop "$P.request" stop; status error
            [ "$(getprop sys.andr36oid.subsystem.prestage_block)" != usb ] || setprop sys.andr36oid.subsystem.prestage_block 0
            return 0
        fi
    fi
    exec 7>"${USB_DRIVE_STORAGE_LOCK:-/data/misc/andr36oid-storage.lock}"
    if ! flock -n 7 7>&7; then
        exec 7>&-; fail storage_busy; setprop "$P.request" stop; status error; return 0
    fi
	setprop "$P.detail" ''
	setprop "$P.vdetail" ''
	setprop "$P.stage" ''
	: >"$STATE/session.log"
	error=
	setprop "$P.error" ''
	# A new request retries a retained recovery journal before opening any LUN.
	result=error
	if ! virtual_recover; then
		fail virtual_recovery
		finish_request
		return 0
	fi
	if cleanup && start_drive; then
		result=idle
		while lease && ! mounted && [ "$(getprop sys.usb.configfs)" = 2 ]; do
			if [ "$(prop scan)" = start ]; then
				if scan_images; then setprop "$P.scan" 'done'; else setprop "$P.scan" error; fi
			fi
			if ! change_disc; then result=error; break; fi
			if ! bind_drive; then result=error; break; fi
			if [ -n "$(prop error)" ]; then result=error; break; fi
			sleep 0.2
		done
		if [ "$result" != error ] && [ "$(prop request)" = start ]; then
			fail watch_drive
			result=error
		fi
	fi
	finish_request
}

# Nothing in flight and nothing left to recover: the helper can exit. Init
# starts it again on the next request (see init.rk30board.rc), so an idle
# console no longer pays for a five-times-a-second getprop loop.
parked() {
	[ ! -e "$STATE/pc/owned" ] || return 1
	[ ! -d "$STATE/virtual" ] && [ ! -e "$STATE/owned" ] && [ ! -e "$STATE/restore" ] &&
		[ ! -e "$STATE/controller" ] && [ ! -d "$F" ] || return 1
	case $(prop request) in start|create|repair|delete|rename) return 1 ;; esac
	[ "$(prop scan)" != start ]
}

main() {
	setprop "$P.parked" 0
	if ! prepare_state; then
		fail prepare_state || true
		setprop "$P.request" stop
		status error
		return 0
	fi
	if [ -d "$STATE/virtual" ] || [ "$(prop state)" = working ]; then
		setprop "$P.request" stop
		setprop "$P.vresult" cancelled
	fi
	setprop "$P.vactive" 0
	# A helper restart recovers the old session, never its old start request.
	if [ -e "$STATE/pc/owned" ]; then
		pc_recover
	elif [ -e "$STATE/owned" ] || [ -e "$STATE/restore" ] || [ -e "$STATE/controller" ] || [ -d "$F" ]; then
		result=idle
		finish_request
	else
		status idle
	fi
	# Creation journals survive a reboot and are recovered only on the same card.
	if ! virtual_recover; then
		setprop "$P.verror" recovery
		setprop "$P.vresult" error
	fi
	trap 'virtual_abort; result=idle; finish_request; setprop "$P.vactive" 0; exit 0' HUP INT TERM
	while :; do
		if [ -d "$STATE/virtual" ]; then
			virtual_ticks=$((${virtual_ticks:-0} + 1))
			if [ "$virtual_ticks" -ge 25 ]; then
				virtual_recover || true
				virtual_ticks=0
			fi
		fi
		if [ -e "$STATE/pc/owned" ]; then
			sleep 2
			pc_recover
			continue
		fi
		if [ "$(prop scan)" = start ]; then
			virtual_recover || true
			if scan_images; then setprop "$P.scan" 'done'; else setprop "$P.scan" error; fi
		fi
		if [ "$(prop request)" = start ]; then
			handle_request
		fi
		case $(prop request) in create|repair|delete|rename) virtual_request ;; esac
		if parked; then
			# Only a clean idle exit sets this. Init uses it to restart the helper
			# for a request that lands while it is exiting; a crash stays stopped.
			setprop "$P.parked" 1
			return 0
		fi
		sleep 0.2
	done
}

# shellcheck disable=SC1090
. "${USB_DRIVE_VIRTUAL:-/system/etc/andr36oid-virtual-drive.sh}"

[ "${USB_DRIVE_TEST:-0}" = 1 ] || main
