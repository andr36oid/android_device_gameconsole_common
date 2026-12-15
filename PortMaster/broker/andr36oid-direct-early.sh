#!/system/bin/sh
# Shared gate for starting graphics during late-fs and for normal admission.
EARLY_OWNER=${A36_EARLY_OWNER:-/dev/.andr36oid-graphics-owner}
EARLY_INTENT=${A36_EARLY_INTENT:-/dev/.andr36oid-early-graphics}
EARLY_KEYS=${A36_BOOT_KEY_STATE:-/dev/.andr36oid-subsystem-start}
EARLY_BOOT_ID=${A36_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}
EARLY_BOOT_GUARD=${A36_BOOT_GUARD:-/dev/.andr36oid-subsystem-boot}
EARLY_KEY_HELPER=${A36_KEYHELD:-/system/bin/andr36oid-keyheld}

early_graphics_claim() {
    ln -sT "$1" "$EARLY_OWNER" 2>/dev/null
}

early_graphics_owned() {
    [ -L "$EARLY_OWNER" ] && [ "$(readlink "$EARLY_OWNER")" = android ]
}

early_graphics_clean() {
    local state control path
    state=${A36_STATE:-/data/local/tmp/portmaster}
    control=${A36_CONTROL:-/data/misc/andr36oid-subsystem}
    [ -d "$state" ] && [ -d "$control" ] || return 1
    for path in \
        "$state"/session.lock "$state"/session.guest-loops "$state"/session.guest-loops.tmp \
        "$state"/session.mixer "$state"/session.mixer.tmp "$state"/session.gamma "$state"/session.brightness \
        "$state"/session.runner "$state"/session.runner.tmp "$state"/session.console "$state"/session.console.tmp \
        "$state"/session.direct-network "$state"/session.direct-network.tmp "$state"/session.handoff \
        "$state"/session.fifo "$state"/session.hw-master "$state"/session.cpu* "$state"/session.live-brightness \
        "$state"/session.loop* "$state"/session.mounts* "$state"/session.network-restored \
        "$state"/audio-route.failed "$state"/mute-guard.failed \
        "$state"/broker.journal "$control"/direct/dirty "$control"/direct/dirty.boot "$control"/direct/card \
        "$control"/release-lifecycle/intent "$control"/release/journal \
        "$control"/partition-update/journal /cache/recovery/command; do
        [ ! -e "$path" ] && [ ! -L "$path" ] || return 1
    done
}

early_graphics_start() {
    local boot sampled
    # Limit the first rollout to the tested Ultra, kernel line and SD layout.
    [ "$(tr -d '\000' < /proc/device-tree/model)" = 'R36 Ultra (experimental)' ] || return 0
    case "$(uname -r)" in 5.10.*) ;; *) return 0 ;; esac
    case "$(getprop ro.bootmode)" in ''|normal|unknown) ;; *) return 0 ;; esac
    [ "$(getprop ro.boot.andr36oid_safe)" != 1 ] || return 0
    [ "$(getprop ro.crypto.type)" != block ] || return 0

    # This worker runs after mount_all --late. Bind the decision to real /data,
    # including the setup certificate, rather than a mirror of mutable policy.
    grep -Fq '/dev/block/platform/ff370000.dwmmc/by-name/userdata /data f2fs ' /proc/mounts || return 0
    /system/bin/andr36oid-direct certified >/dev/null 2>&1 || return 0
    "$EARLY_KEY_HELPER" --early-android-policy || return 0
    early_graphics_clean || return 0
    [ "$(getprop sys.andr36oid.subsystem.direct_exec_failed)" != 1 ] || return 0
    [ ! -e "$EARLY_KEYS" ] && [ ! -L "$EARLY_KEYS" ] || return 0
    [ ! -e "$EARLY_KEYS.lock" ] && [ ! -L "$EARLY_KEYS.lock" ] || return 0
    [ ! -e "$EARLY_BOOT_GUARD" ] && [ ! -L "$EARLY_BOOT_GUARD" ] || return 0

    # Announce before checking property readiness. If admission already
    # passed the intent check, the properties are already ready and this
    # worker must leave graphics to that earlier admission.
    mkdir "$EARLY_INTENT" 2>/dev/null || return 0
    [ "$(getprop ro.persistent_properties.ready)" != true ] || return 0
    "$EARLY_KEY_HELPER" --early-start-clear || return 0
    read -r sampled _ < /proc/uptime || return 0
    read -r boot < "$EARLY_BOOT_ID" || return 0
    [ -n "$boot" ] || return 0

    # Publish the same snapshot used by the stock sampler. A held key or an
    # unreadable pad leaves the ordinary sampling time and Linux path intact.
    umask 077
    mkdir "$EARLY_KEYS.lock" 2>/dev/null || return 0
    if ! printf 'format=1\nboot=%s\nuptime=%s\nheld=0\n' "$boot" "$sampled" > "$EARLY_KEYS.lock/snapshot" ||
        ! mv -f "$EARLY_KEYS.lock/snapshot" "$EARLY_KEYS"; then
        rm -f "$EARLY_KEYS.lock/snapshot"
        rmdir "$EARLY_KEYS.lock"
        return 0
    fi

    # Admission and early graphics race for one per-boot owner. Once Android
    # owns the display, automatic Linux launch must wait for another reboot.
    early_graphics_claim android || return 0
    mkdir "$EARLY_BOOT_GUARD" 2>/dev/null || return 0
    setprop ctl.start vendor.hwcomposer-2-1
    setprop ctl.start hwcomposer-2-1
    setprop ctl.start surfaceflinger
    # SurfaceFlinger starts the stock boot animation once it is ready.
}
