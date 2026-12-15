#!/system/bin/sh
# Switch the RK3326 GPU after Android has released all kbase handles.
set -u
state=$2
gpu=ff400000.gpu
platform=/sys/bus/platform
dev=$platform/devices/$gpu
drivers=$platform/drivers
saved=$state/gpu.override
owned_sched=$state/gpu.scheduler

driver() {
    local target
    target=$(readlink "$dev/driver" 2>/dev/null) || target=
    printf '%s\n' "${target##*/}"
}

loaded() { grep -q "^$1 " /proc/modules; }

mali_holders() {
    ls -l /proc/[0-9]*/fd/* 2>/dev/null |
        awk '/ -> \/dev\/mali[0-9]+( \(deleted\))?$/ {print}'
    grep -lE '[[:space:]]/dev/mali[0-9]+( \(deleted\))?$' /proc/[0-9]*/maps 2>/dev/null || true
}

check_gpu() {
    [ "$(driver)" = mali ] && [ -c /dev/mali0 ] &&
        [ -w "$dev/driver_override" ] &&
        [ -w "$drivers/mali/unbind" ] && [ -w "$drivers/mali/bind" ] &&
        [ -r /vendor/lib/modules/panfrost.ko ] &&
        [ -r /vendor/lib/modules/gpu-sched.ko ] &&
        [ -r "$dev/of_node/compatible" ] &&
        tr '\000' '\n' < "$dev/of_node/compatible" | grep -Fxq 'arm,mali-bifrost'
}

kbase_alias() {
    local candidate node target
    target=$(readlink -f "$dev") || return 1
    for candidate in /sys/class/misc/mali[0-9]*; do
        [ "$(readlink -f "$candidate/device" 2>/dev/null)" = "$target" ] || continue
        node=/dev/${candidate##*/}
        [ "$node" != /dev/mali0 ] && [ -c "$node" ] || continue
        [ ! -e /dev/mali0 ] && ln -s "$node" /dev/mali0 || return 1
        printf 'PanVK: kbase registered %s, restored its /dev/mali0 alias\n' "$node"
        return 0
    done
    return 1
}

restore_gpu() {
    local old n
    [ -f "$saved" ] || return 0
    printf 'mali\n' > "$dev/driver_override" || return 1
    if loaded panfrost; then rmmod panfrost || return 1; fi
    if [ "$(driver)" != mali ]; then
        [ -z "$(driver)" ] && printf '%s\n' "$gpu" > "$drivers/mali/bind" || return 1
    fi
    n=0
    until [ "$(driver)" = mali ] && [ -c /dev/mali0 ]; do
        kbase_alias || :
        [ "$n" -lt 30 ] || return 1
        n=$((n + 1))
        sleep 0.1
    done
    old=$(cat "$saved")
    [ "$old" != '(null)' ] || old=
    printf '%s\n' "$old" > "$dev/driver_override" || return 1
    if [ -f "$owned_sched" ]; then
        if loaded gpu_sched; then rmmod gpu_sched || return 1; fi
        rm "$owned_sched"
    fi
    rm "$saved"
    echo "PanVK: kbase restored"
}

enter_gpu() {
    local holders alias candidate n
    check_gpu && [ ! -f "$saved" ] && ! loaded panfrost || return 1
    holders=$(mali_holders)
    if [ -n "$holders" ]; then
        printf 'PanVK: Mali still in use\n%s\n' "$holders"
        return 1
    fi
    alias=
    if [ -L /dev/mali0 ]; then
        alias=$(readlink /dev/mali0) || return 1
        case "$alias" in /dev/mali[0-9]*) ;; *) return 1 ;; esac
        candidate=/sys/class/misc/${alias##*/}
        [ "$(readlink -f "$candidate/device")" = "$(readlink -f "$dev")" ] || return 1
    fi
    cat "$dev/driver_override" > "$saved" || return 1
    if ! loaded gpu_sched; then
        : > "$owned_sched"
        insmod /vendor/lib/modules/gpu-sched.ko || return 1
    fi
    printf 'panfrost\n' > "$dev/driver_override" || return 1
    printf '%s\n' "$gpu" > "$drivers/mali/unbind" || return 1
    [ -z "$(driver)" ] || return 1
    if [ -n "$alias" ]; then rm /dev/mali0 || return 1; fi
    insmod /vendor/lib/modules/panfrost.ko || return 1
    n=0
    while [ "$n" -lt 30 ]; do
        if [ "$(driver)" = panfrost ]; then
            for candidate in /sys/class/drm/renderD*; do
                [ "$(readlink -f "$candidate/device" 2>/dev/null)" = "$(readlink -f "$dev")" ] || continue
                [ -c "/dev/dri/${candidate##*/}" ] || continue
                printf 'PanVK: bound %s at /dev/dri/%s\n' "$gpu" "${candidate##*/}"
                return 0
            done
        fi
        n=$((n + 1))
        sleep 0.1
    done
    return 1
}

case "$1" in
    check) check_gpu ;;
    enter) enter_gpu ;;
    exit) restore_gpu ;;
    *) exit 2 ;;
esac
