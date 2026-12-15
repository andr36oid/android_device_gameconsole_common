#!/system/bin/sh
# Runs in init's admission exec before zygote, in place of a direct
# "andr36oid-subsystem.sh direct-prepare". When this start cannot go straight
# into a Linux system (Android is the default, no boot menu, START not held, no
# failed or dirty session, no session journal to recover), it releases Android
# at once, as direct_open_android does, and leaves the boot records to the full
# admission, which runs in the background (andr36oid-subsystem-record) and comes
# to the same "intentional Android" result. In every other case, or when the
# START snapshot cannot be read, it runs the full admission here as before.
# Every getprop is a process on this CPU: no more of them than needed.
FULL=${A36_DIRECT_FULL:-/system/etc/andr36oid-subsystem.sh}
STATE=${A36_STATE:-/data/local/tmp/portmaster}
KEYS=${A36_BOOT_KEY_STATE:-/dev/.andr36oid-subsystem-start}
BOOT_ID=${A36_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}

early_owned=0
early_lib=${A36_EARLY_LIB:-/system/etc/andr36oid-direct-early.sh}
if [ -r "$early_lib" ]; then
    . "$early_lib"
    if [ -d "$EARLY_INTENT" ]; then
        early_graphics_claim admission || {
            if early_graphics_owned; then early_owned=1; fi
        }
    fi
fi

release_android() {
    setprop sys.andr36oid.subsystem.boot_cover 0
    setprop sys.andr36oid.subsystem.direct 0
    setprop sys.andr36oid.framework.allowed 1
    setprop sys.andr36oid.graphics.start 1
}

full() {
    if [ "$early_owned" = 1 ]; then
        # The display already belongs to Android this boot. Keep a later
        # policy change for the next boot and leave recovery records intact.
        mkdir -p "$EARLY_BOOT_GUARD"
        setprop sys.andr36oid.boottarget android
        release_android
        exit 0
    fi
    exec /system/bin/sh "$FULL" direct-prepare
}

default=$(getprop persist.andr36oid.subsystem.default)
if [ "$early_owned" = 1 ]; then
    [ "$default" = android ] && early_graphics_clean || full
else
    [ "$default" != subsystem ] || full
fi
[ "$(getprop persist.andr36oid.subsystem.boot_menu)" != 1 ] || full
[ "$(getprop persist.andr36oid.subsystem.dirty)" != 1 ] || full
[ "$(getprop sys.andr36oid.subsystem.direct_exec_failed)" != 1 ] || full
[ ! -e "$STATE/session.lock" ] && [ ! -L "$STATE/session.lock" ] || full

# The early START snapshot (andr36oid-boot-key.sh): format=1, this boot, held=0.
[ -f "$KEYS" ] && [ ! -L "$KEYS" ] || full
format= boot= held=
while IFS='=' read -r key value; do
	case $key in
	format) format=$value ;;
	boot) boot=$value ;;
	held) held=$value ;;
	esac
done <"$KEYS"
read -r current <"$BOOT_ID" || full
[ "$format" = 1 ] && [ -n "$boot" ] && [ "$boot" = "$current" ] && [ "$held" = 0 ] || full

release_android
setprop ctl.start andr36oid-subsystem-record
exit 0
