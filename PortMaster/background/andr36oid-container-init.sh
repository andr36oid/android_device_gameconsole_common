#!/system/bin/sh
# Android-only setup; never invoke this wrapper in host tests.
set -eu
[ -x /system/bin/getprop ] && [ "$(id -u)" = 0 ] || exit 125
background_unavailable() {
    echo 'Container cgroup support is unavailable on this kernel layout.' >&2
    /system/bin/setprop sys.andr36oid.containers.unavailable 1
    # ctl.stop also cancels a queued restart if this process has already exited.
    /system/bin/setprop ctl.stop andr36oid-background
    exit 125
}
export A36_CONTAINER_HOME=/data/misc/andr36oid-containers
export A36_NSRUN=/system/bin/andr36oid-nsrun
export A36_CONTAINER_NET=/system/bin/andr36oid-container-net.sh
export A36_CONTAINER_SCRIPT=/system/bin/andr36oid-container.sh
export A36_HOST_SH=/system/bin/sh
export A36_DNS_FILE=$A36_CONTAINER_HOME/android-resolv.conf
export A36_CONTAINER_LOCKS=/data/misc/andr36oid-subsystem/container-leases
mkdir -p "$A36_CONTAINER_HOME" "$A36_CONTAINER_LOCKS"
chmod 755 "$A36_CONTAINER_HOME"
if [ -f /dev/memcg/memory.limit_in_bytes ] && [ -f /dev/cpuctl/cpu.shares ]; then
    export A36_CGROUP_ROOT=/dev/andr36oid-background/cgroups
    export A36_ESCAPE_CGROUP=/acct/andr36oid-background
    export A36_ESCAPE_MEMCG=/dev/memcg/andr36oid-supervisors
    if [ -f /sys/fs/cgroup/cgroup.controllers ]; then
        export A36_CGROUP2_ANCHOR=/sys/fs/cgroup/andr36oid-background-anchors
        mkdir -p "$A36_CGROUP2_ANCHOR"
    fi
    mkdir -p "$A36_CGROUP_ROOT" /dev/memcg/andr36oid-background /dev/cpuctl/andr36oid-background "$A36_ESCAPE_CGROUP" "$A36_ESCAPE_MEMCG"
    echo 1 > /dev/memcg/andr36oid-background/memory.use_hierarchy
    [ -L "$A36_CGROUP_ROOT/memory" ] || ln -s /dev/memcg/andr36oid-background "$A36_CGROUP_ROOT/memory"
    [ -L "$A36_CGROUP_ROOT/cpu" ] || ln -s /dev/cpuctl/andr36oid-background "$A36_CGROUP_ROOT/cpu"
    mkdir -p /dev/andr36oid-background/systemd
    if ! grep -q ' /dev/andr36oid-background/systemd ' /proc/mounts; then
        mount -t cgroup -o none,name=systemd,nodev,nosuid,noexec none /dev/andr36oid-background/systemd
    fi
    mkdir -p /dev/andr36oid-background/systemd/guests
    [ -L "$A36_CGROUP_ROOT/systemd" ] || ln -s /dev/andr36oid-background/systemd/guests "$A36_CGROUP_ROOT/systemd"
    if grep -q '^pids[[:space:]].*[[:space:]]1$' /proc/cgroups; then
        mkdir -p /dev/andr36oid-background/pids
        if ! grep -q ' /dev/andr36oid-background/pids ' /proc/mounts; then
            mount -t cgroup -o pids,nodev,nosuid,noexec none /dev/andr36oid-background/pids
        fi
        mkdir -p /dev/andr36oid-background/pids/guests
        [ -L "$A36_CGROUP_ROOT/pids" ] || ln -s /dev/andr36oid-background/pids/guests "$A36_CGROUP_ROOT/pids"
    fi
else
    # Alternate unified device layout. Never reconfigure the hierarchy root here.
    export A36_CGROUP_ROOT=/sys/fs/cgroup/andr36oid-background
    [ -d "$A36_CGROUP_ROOT" ] || background_unavailable
    # Android accounting escape remains necessary if init tracks cpuacct elsewhere.
    if [ -f /acct/cgroup.procs ]; then
        export A36_ESCAPE_CGROUP=/acct/andr36oid-background
        mkdir -p "$A36_ESCAPE_CGROUP"
    fi
fi
exec /system/bin/sh /system/bin/andr36oid-container.sh "$@"
