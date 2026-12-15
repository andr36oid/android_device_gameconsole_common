#!/system/bin/sh
# shellcheck shell=ksh
# andr36oid-smbd: the console as a network drive (SMB 2.1 or newer). Runs only while the switch
# in Settings > Storage > Network folder is on. The app writes the password's hash to
# $DIR/passwd; the user is "andr36oid" and everything is done as root behind the storage views,
# so files get the owners apps expect.

DIR=/data/misc/andr36oid-smbd
G=/system/gnu
RUN=/dev/a36smb

umask 022
# Samba asks for users by name and Android has no list of them
grep -q "^root:" /etc/passwd 2>/dev/null || mount -o bind "$G/etc/passwd" /system/etc/passwd
grep -q "^root:" /etc/group 2>/dev/null || mount -o bind "$G/etc/group" /system/etc/group
[ -s "$DIR/passwd" ] || exit 1
mkdir -p "$RUN" "$DIR/state" && chmod 700 "$RUN" "$DIR/state"
{
	cat <<-CONF
	[global]
	server role = standalone server
	netbios name = ANDR36OID
	server string = andr36oid
	workgroup = WORKGROUP
	disable netbios = yes
	smb ports = 445
	server min protocol = SMB2_10
	map to guest = never
	restrict anonymous = 2
	passdb backend = smbpasswd:$DIR/passwd
	username map = $RUN/users
	private dir = $DIR/state
	state directory = $DIR/state
	cache directory = $RUN
	lock directory = $RUN
	pid directory = $RUN
	ncalrpc dir = $RUN/rpc
	winbind nss info = template
	load printers = no
	printing = bsd
	printcap name = /dev/null
	disable spoolss = yes
	multicast dns register = no
	unix extensions = no
	store dos attributes = no
	ea support = no
	map archive = no
	dos filemode = no
	deadtime = 15
	max smbd processes = 12
	socket options = TCP_NODELAY
	use sendfile = yes
	log level = 0
	logging = file
	log file = $RUN/log
	max log size = 200
	veto files = /.Trash*/.android_secure/
	guest account = media_rw
	force user = root
	read only = no
	create mask = 0664
	directory mask = 0775
	CONF
	for d in /mnt/media_rw/*; do
		[ -d "$d" ] || continue
		n=$(basename "$d"); [ -d "$d/bios" ] && [ -z "$seen" ] && { n=EASYROMS; seen=1; }
		grep -q " $d " /proc/mounts && printf '[%s]\npath = %s\n' "$n" "$d"
	done
	printf '[Internal storage]\npath = /mnt/runtime/default/emulated/0\n'
} >"$RUN/smb.conf"
echo "root = andr36oid" >"$RUN/users"
# The share list lives in the folder for temporary files, and Android has no /tmp
export TMPDIR="$RUN"
exec "$G/smb/smbd" --foreground --no-process-group -s "$RUN/smb.conf" -l "$RUN"
