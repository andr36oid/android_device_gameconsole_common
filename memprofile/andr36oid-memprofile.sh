#!/system/bin/sh
# Memory profile by RAM size. init runs this on early-init (init.rk30board.rc): before logd
# and lmkd start ("on init") and read ro.config.low_ram / ro.lmk.*, before the swappiness
# write ("on init"), and long before zygote reads dalvik.vm.* (zygote-start).
# It only sets ro.andr36oid.mem.* values; init.rk30board.rc copies them into the real
# properties right after it, with the 1 GB values as defaults. So a 1 GB console gets
# exactly what it had before, also when this script fails.
#
# androidboot.andr36oid_memprofile=1g|2g on the kernel command line forces a profile;
# init passes its value as $1 (no getprop: each fork costs boot time).

profile=1g
kb=0
while read -r key value unit; do
	if [ "$key" = MemTotal: ]; then
		kb=$value
		break
	fi
done </proc/meminfo
case $kb in '' | *[!0-9]*) kb=0 ;; esac

case "$1" in
1g) ;;
2g) profile=2g ;;
*)
	# 1 GB consoles report about 1,000,000 kB, BigNug (2 GB) 2,032,292 kB.
	[ "$kb" -ge 1572864 ] && profile=2g
	;;
esac

if [ $profile = 2g ]; then
	# lmkd: kill on page-cache thrashing only once all of it refaults (Go value: 30%),
	# decaying 10% per step (Go: 50%). Fewer, later kills when 32 apps are kept.
	setprop ro.andr36oid.mem.thrashing_limit 100
	setprop ro.andr36oid.mem.thrashing_limit_decay 10
	# Java heap caps of a 2 GB phone (AOSP phone-xhdpi-2048-dalvik-heap.mk): a cap, not a
	# reservation, so it costs nothing until an app needs it. heapmaxfree stays 2m: 8m
	# measured no faster and lets every app keep up to 6 MB more free heap.
	setprop ro.andr36oid.mem.heapgrowthlimit 192m
	setprop ro.andr36oid.mem.heapsize 512m
	# Swap app memory to zram less eagerly (100 on 1 GB): with 32 apps kept, 60 cut swap-outs
	# to a fifth and memory stall time to half on BigNug. A Kernel Tweaks choice still wins.
	setprop ro.andr36oid.mem.swappiness 60
	# ro.config.low_ram stays true: switching Android Go off measured no faster on
	# BigNug and cost 15-55 MiB. To try it: setprop ro.andr36oid.mem.low_ram false
fi
setprop ro.andr36oid.mem.profile $profile
