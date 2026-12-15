#!/system/bin/sh
# shellcheck shell=ksh
# andr36oid-netfolder: the root half of Settings > Storage > Network folder. Puts one folder
# shared by a PC or NAS (SMB 2.1 or newer) into the internal storage as "Network", for every
# app. The app writes $DIR/config (server, share, user, pass, port: one "key=value" line each)
# and starts us; what to do is in $DIR/request: on or off. "boot" as an argument waits for the
# network and then does on.
# Status: "on", "off", "working" or "error WHAT" in $DIR/status.

DIR=/data/misc/andr36oid-netfolder
HERE=/mnt/andr36oid-net
SHOWN=/mnt/runtime/default/emulated/0/Network
DATA=/data/media/0/Network

status() { echo "$*" >"$DIR/status.tmp" && chmod 644 "$DIR/status.tmp" && chown system:system "$DIR/status.tmp" && mv -f "$DIR/status.tmp" "$DIR/status"; }
value() { sed -n "s/^$1=//p" "$DIR/config" | head -n 1; }

off() {
	local n=0
	while grep -q " $SHOWN " /proc/mounts && [ $n -lt 8 ]; do umount -l "$SHOWN"; n=$((n + 1)); done
	while grep -q " $HERE " /proc/mounts && [ $n -lt 16 ]; do umount -l "$HERE"; n=$((n + 1)); done
	# Only an empty folder: a user may have made one of that name
	rmdir "$DATA" 2>/dev/null
	return 0
}

on() {
	local server share user pass port ip opts why
	server=$(value server) share=$(value share) user=$(value user) pass=$(value pass) port=$(value port)
	[ -n "$server" ] && [ -n "$share" ] || { status "error config"; return; }
	case "$server$share$user" in *[,\"]*) status "error config"; return ;; esac
	status working
	off
	# cifs wants a number: ping looks the name up the way Android does
	ip=$(ping -c 1 -W 4 "$server" 2>/dev/null | sed -n '1s/^PING [^(]*(\([0-9.]*\)).*/\1/p')
	[ -n "$ip" ] || { status "error server"; return; }
	grep -qw cifs /proc/filesystems || insmod /vendor/lib/modules/cifs.ko || { status "error kernel"; return; }
	mkdir -p "$HERE" "$DATA" && chown media_rw:media_rw "$DATA" && chmod 775 "$DATA"
	opts="ip=$ip,uid=1023,gid=9997,file_mode=0664,dir_mode=0775,iocharset=utf8,soft,nosuid,nodev,noexec"
	[ -z "$port" ] || opts="$opts,port=$port"
	if [ -n "$user" ]; then
		# A comma in the password is written twice for mount
		opts="$opts,user=$user,pass=$(printf %s "$pass" | sed 's/,/,,/g')"
	else
		opts="$opts,guest,sec=none"
	fi
	why=$(timeout -k 2 40 mount -t cifs -o "$opts" "//$server/$share" "$HERE" 2>&1)
	if ! grep -q " $HERE " /proc/mounts; then
		off
		case $why in
		*ermission*|*"ey "*) status "error login" ;;
		*"o such"*) status "error share" ;;
		*) status "error server" ;;
		esac
		return
	fi
	# The storage views of all apps share their mounts: once here is in all of them
	mount -o bind "$HERE" "$SHOWN" && status on || { off; status "error kernel"; }
}

umask 077
case ${1:-$(cat "$DIR/request" 2>/dev/null)} in
on) on ;;
boot)
	status off
	n=0
	while [ $n -lt 12 ]; do
		n=$((n + 1)); sleep 10
		[ -n "$(getprop net.dns1)" ] || ip route get 1.1.1.1 >/dev/null 2>&1 || continue
		on; [ "$(cat "$DIR/status")" != "error server" ] && break
	done ;;
off) off; status off ;;
esac
