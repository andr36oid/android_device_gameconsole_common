#!/system/bin/sh
# Broker-only root interface. Values in descriptors are data, never shell code.
set -eu
umask 077
BASE=${A36_CONTAINER_HOME:-/data/misc/andr36oid-containers}
NS=${A36_NSRUN:-/system/bin/andr36oid-nsrun}
NET=${A36_CONTAINER_NET:-/system/bin/andr36oid-container-net.sh}
SH=${A36_HOST_SH:-/system/bin/sh}
SELF=${A36_CONTAINER_SCRIPT:-$0}
CG=${A36_CGROUP_ROOT:-/sys/fs/cgroup/andr36oid-background}
CG2_ANCHOR=${A36_CGROUP2_ANCHOR:-}
LOCKS=${A36_CONTAINER_LOCKS:-$BASE/locks}
STORAGE_LOCK=${A36_STORAGE_LOCK:-/data/misc/andr36oid-storage.lock}
fail() { echo "container: $*" >&2; exit 1; }
valid_id() { case "$1" in ''|*[!a-zA-Z0-9_-]*) fail 'invalid container id';; esac; [ "${#1}" -le 64 ] || fail 'container id is too long'; }
value() { sed -n "s/^$2=//p" "$1"; }
put() {
    # Caller holds the management lock. Keys come from the whitelist below.
    sed "/^$2=/d" "$1" > "$1.tmp"
    printf '%s=%s\n' "$2" "$3" >> "$1.tmp"
    mv "$1.tmp" "$1"
}
load() {
    valid_id "$1"; ID=$1; D=$BASE/containers/$ID; F=$D/descriptor
    [ -f "$F" ] && [ ! -L "$D" ] || fail 'container not found'
    ROOT=$(value "$F" root); TYPE=$(value "$F" root_type)
    KIND=$(value "$F" init); NETWORK=$(value "$F" network)
    MEM=$(value "$F" memory_mb); CPU=$(value "$F" cpu_shares); PIDS=$(value "$F" pids)
    CPU_PERCENT=$(value "$F" cpu_percent); CPU_PERCENT=${CPU_PERCENT:-50}
    case "$CPU_PERCENT" in 10|25|50|100|200) :;; *) fail 'invalid CPU time limit';; esac
    STATE=$(value "$F" state); TIMEOUT=$(value "$F" stop_seconds)
}
alive() {
    [ -f "$D/run/state" ] || return 1
    case "$(value "$D/run/state" status)" in starting|running|stopping) :;; *) return 1;; esac
    SUP=$(value "$D/run/state" supervisor); TICKS=$(value "$D/run/state" supervisor_start)
    [ "$(value "$D/run/state" boot)" = "$(cat /proc/sys/kernel/random/boot_id)" ] || return 1
    case "$SUP:$TICKS" in *[!0-9:]*|:*) return 1;; esac
    [ "$SUP" -gt 1 ] && [ "$TICKS" != 0 ] || return 1
    [ "$("$NS" identity "$SUP" 2>/dev/null || :)" = "$TICKS" ]
}
init_alive() {
    [ -f "$D/run/state" ] || return 1
    [ "$(value "$D/run/state" boot)" = "$(cat /proc/sys/kernel/random/boot_id)" ] || return 1
    INIT_PID=$(value "$D/run/state" pid); INIT_START=$(value "$D/run/state" process_start)
    case "$INIT_PID:$INIT_START" in *[!0-9:]*|:*) return 1;; esac
    [ "$INIT_PID" -gt 1 ] && [ "$INIT_START" != 0 ] || return 1
    [ "$("$NS" identity "$INIT_PID" 2>/dev/null || :)" = "$INIT_START" ]
}

# The serve loop ends itself while there is nothing to look after. It may be about to
# do that right now, hence the second start.
supervise() {
    [ -x /system/bin/setprop ] || return 0
    /system/bin/setprop ctl.start andr36oid-background || :
    ( sleep 3; /system/bin/setprop ctl.start andr36oid-background ) >/dev/null 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
}

refresh_dns() {
    local helper temporary
    helper=${A36_DNS_HELPER:-/system/bin/andr36oid-direct}
    [ -x "$helper" ] || return 0
    temporary=$(mktemp "$BASE/.dns.XXXXXX") || return 1
    if timeout -k 1 2 "$helper" dns-snapshot > "$temporary"; then
        # During a bounded hand-back, an initializing ConnectivityService can
        # temporarily publish no default DNS. Keep the last real server until
        # the new one arrives, rather than creating an extra resolver outage.
        if ! grep -q '^nameserver ' "$temporary" && [ -f "$BASE/network-return" ] && [ -f "$BASE/network-return.dns" ]; then
            local return_boot return_deadline return_table current_boot up ignored
            read -r return_boot return_deadline return_table < "$BASE/network-return" || :
            current_boot=$(cat /proc/sys/kernel/random/boot_id)
            read -r up ignored < /proc/uptime;up=${up%%.*}
            case "${return_deadline:-}" in ''|*[!0-9]*) :;; *)
                if [ "${return_boot:-}" = "$current_boot" ] && [ "$up" -lt "$return_deadline" ]; then
                    cat "$BASE/network-return.dns" > "$temporary"
                fi;; esac
        fi
        # Keep the inode: running namespaces bind this file's content, not its name.
        if ! cmp -s "$temporary" "${A36_DNS_FILE:-$BASE/android-resolv.conf}"; then
            cat "$temporary" > "${A36_DNS_FILE:-$BASE/android-resolv.conf}"
            chmod 0644 "${A36_DNS_FILE:-$BASE/android-resolv.conf}"
        fi
    fi
    rm -f "$temporary"
}
write_resolver() {
    local dns mode resolver
    dns=$(value "$F" dns); mode=$(value "$F" dns_mode)
    case "$dns:$mode" in android:*|:*|1.1.1.1:)
        resolver=${A36_DNS_FILE:-$BASE/android-resolv.conf}
        if [ -f "$resolver" ]; then
            cmp -s "$resolver" "$D/run/resolv.conf" || cat "$resolver" > "$D/run/resolv.conf"
        fi;;
    *) printf 'nameserver %s\n' "$dns" > "$D/run/resolv.conf";; esac
    [ ! -f "$D/run/resolv.conf" ] || chmod 0644 "$D/run/resolv.conf"
}

mark_draining() {
    local temporary
    temporary=$(mktemp "$BASE/.draining.XXXXXX") || return 1
    printf '%s %s %s\n' "$(cat /proc/sys/kernel/random/boot_id)" "$$" "$("$NS" identity "$$")" > "$temporary" &&
        mv -f "$temporary" "$BASE/draining"
}
admission_ready() (
    [ -f "$BASE/draining" ] || return 0
    # A live drain/shutdown must keep refusing new work. Legacy empty markers
    # and dead owners self-heal only after both supervisors and orphan inits die.
    if [ -x /system/bin/getprop ]; then
        [ -z "$(/system/bin/getprop sys.powerctl)" ] || return 1
        case "$(/system/bin/getprop sys.andr36oid.subsystem.prestage_block)" in ''|0) :;; *) return 1;; esac
    fi
    read -r drain_boot drain_pid drain_start < "$BASE/draining" || :
    case "${drain_pid:-}:${drain_start:-}" in *[!0-9:]*|:*|*:) :;; *)
        if [ "${drain_boot:-}" = "$(cat /proc/sys/kernel/random/boot_id)" ] &&
           [ "$("$NS" identity "$drain_pid" 2>/dev/null || :)" = "$drain_start" ]; then return 1; fi;; esac
    for descriptor in "$BASE"/containers/*/descriptor; do
        [ -f "$descriptor" ] || continue
        candidate=${descriptor%/descriptor}; candidate=${candidate##*/}
        load "$candidate"
        if alive || init_alive; then return 1; fi
    done
    rm -f "$BASE/draining"
)

limit_v2() {
    [ -d "$CG" ] || fail 'cgroup root was not provisioned by init'
    [ -f "$CG/cgroup.controllers" ] || fail 'not a unified cgroup root'
    # Only a subtree owned by this runner is changed. Parent delegation is an integration prerequisite.
    for ctl in memory cpu pids; do
        if tr ' ' '\n' < "$CG/cgroup.controllers" | grep -qx "$ctl"; then
            printf '+%s\n' "$ctl" > "$CG/cgroup.subtree_control"
        fi
    done
    mkdir -p "$CG/$ID"
    [ -f "$CG/$ID/memory.max" ] || fail 'memory controller unavailable'
    [ -f "$CG/$ID/cpu.max" ] || fail 'CPU time controller unavailable'
    printf '%s 100000\n' "$((CPU_PERCENT * 1000))" > "$CG/$ID/cpu.max"
    printf '%s\n' "$((MEM * 1048576))" > "$CG/$ID/memory.max"
    [ ! -f "$CG/$ID/memory.swap.max" ] || echo 0 > "$CG/$ID/memory.swap.max"
    [ ! -f "$CG/$ID/memory.oom.group" ] || echo 1 > "$CG/$ID/memory.oom.group"
    if [ -f "$CG/$ID/cpu.weight" ]; then
        weight=$((CPU * 100 / 1024)); [ "$weight" -ge 1 ] || weight=1
        printf '%s\n' "$weight" > "$CG/$ID/cpu.weight"
    fi
    [ ! -f "$CG/$ID/pids.max" ] || printf '%s\n' "$PIDS" > "$CG/$ID/pids.max"
}
limit_v1() {
    # These dedicated roots must already be mounted/delegated by init. Do not mount host hierarchies here.
    for ctl in memory cpu; do [ -d "$CG/$ctl" ] || fail "missing $ctl cgroup root"; done
    mkdir -p "$CG/memory/$ID" "$CG/cpu/$ID"
    [ -f "$CG/cpu/$ID/cpu.cfs_quota_us" ] && [ -f "$CG/cpu/$ID/cpu.cfs_period_us" ] || fail 'CPU time controller unavailable'
    printf '100000\n' > "$CG/cpu/$ID/cpu.cfs_period_us"
    printf '%s\n' "$((CPU_PERCENT * 1000))" > "$CG/cpu/$ID/cpu.cfs_quota_us"
    echo "$((MEM * 1048576))" > "$CG/memory/$ID/memory.limit_in_bytes"
    [ ! -f "$CG/memory/$ID/memory.memsw.limit_in_bytes" ] || echo "$((MEM * 1048576))" > "$CG/memory/$ID/memory.memsw.limit_in_bytes"
    echo "$CPU" > "$CG/cpu/$ID/cpu.shares"
    if [ -d "$CG/pids" ]; then mkdir -p "$CG/pids/$ID"; echo "$PIDS" > "$CG/pids/$ID/pids.max"; fi
}
cleanup_cg() {
    if [ -f "$CG/cgroup.controllers" ]; then
        # systemd may leave empty descendants; only the selected owned subtree is walked.
        [ ! -d "$CG/$ID" ] || find "$CG/$ID" -depth -type d -exec rmdir '{}' \; 2>/dev/null || :
    else
        for ctl in memory cpu pids systemd; do
            [ ! -d "$CG/$ctl/$ID" ] || find "$CG/$ctl/$ID" -depth -type d -exec rmdir '{}' \; 2>/dev/null || :
        done
        if [ -n "$CG2_ANCHOR" ] && [ -d "$CG2_ANCHOR/$ID" ]; then
            find "$CG2_ANCHOR/$ID" -depth -type d -exec rmdir '{}' \; 2>/dev/null || :
        fi
    fi
}
history_call() {
    [ -n "${A36_HISTORY_ID:-}" ] || return 0
    local history_command
    history_command=$1; shift
    timeout -k 1 2 "$A36_HISTORY_HELPER" attempt "$history_command" "$A36_HISTORY_STATE" "$A36_HISTORY_ID" "$@" >/dev/null 2>&1 || :
}
history_failed() {
    history_call fail "${A36_HISTORY_CAUSE:-system_start_failed}"
    history_call end failed android_running startup_failed "background:$ID"
}
start_one() (
    admission_ready || fail 'storage is being released'
    load "$1"; shift
    if alive || init_alive; then fail 'container already running'; fi
    A36_HISTORY_HELPER=${A36_HISTORY_HELPER:-/system/bin/andr36oid-direct}
    A36_HISTORY_STATE=${A36_HISTORY_STATE:-/data/local/tmp/portmaster}
    A36_HISTORY_ID=
    if [ -x "$A36_HISTORY_HELPER" ]; then
        A36_HISTORY_ID=$(timeout -k 1 2 "$A36_HISTORY_HELPER" attempt begin "$A36_HISTORY_STATE" "$ID" "$(value "$F" name)" "${A36_HISTORY_TRIGGER:-adb}" 2>/dev/null) || A36_HISTORY_ID=
        export A36_HISTORY_HELPER A36_HISTORY_STATE A36_HISTORY_ID
        history_call kind background
        history_call step 1 begin starting; history_call step 1 end ok
        trap 'history_failed' EXIT
    fi
    cleanup_cg
    A36_HISTORY_CAUSE=background_limits_failed
    mkdir -p "$D/run" "$D/writable" "$LOCKS"; chmod 755 "$BASE" "$BASE/containers" "$D" "$D/run"
    set -- "$NS" run --daemon --id "$ID" --lower "$ROOT" --lower-type "$TYPE" --rundir "$D/run" --lock "$LOCKS/$ID.lock" --console "$D/run/console.log" --init "$KIND" --stop-timeout "$TIMEOUT"
    if [ -f "$CG/cgroup.controllers" ]; then
        limit_v2
        set -- "$@" --cgroup "$CG/$ID" --cgroup2-root "$CG/$ID"
    else
        if [ -f /sys/fs/cgroup/cgroup.controllers ]; then
            [ -n "$CG2_ANCHOR" ] && [ -f "$CG2_ANCHOR/cgroup.controllers" ] || fail 'mixed cgroups require an owned unified anchor'
            mkdir -p "$CG2_ANCHOR/$ID"
            set -- "$@" --cgroup "$CG2_ANCHOR/$ID"
        fi
        limit_v1
        set -- "$@" --cgroup "$CG/memory/$ID" --cgroup "$CG/cpu/$ID"
        [ ! -d "$CG/pids/$ID" ] || set -- "$@" --cgroup "$CG/pids/$ID"
        if [ "$KIND" = systemd ] || [ "$KIND" = auto ]; then
            [ ! -d "$CG/systemd" ] || { mkdir -p "$CG/systemd/$ID"; set -- "$@" --cgroup "$CG/systemd/$ID" --cgroup1-systemd "$CG/systemd/$ID"; }
        fi
    fi
    # Android's init service accounting hierarchy is separate from guest memory limits.
    if [ -n "${A36_ESCAPE_CGROUP:-}" ]; then
        mkdir -p "$A36_ESCAPE_CGROUP/$ID"
        set -- "$@" --escape-cgroup "$A36_ESCAPE_CGROUP/$ID"
    fi
    if [ -n "${A36_ESCAPE_MEMCG:-}" ]; then
        mkdir -p "$A36_ESCAPE_MEMCG/$ID"
        set -- "$@" --escape-cgroup "$A36_ESCAPE_MEMCG/$ID"
    fi
    if [ "$STATE" = image ]; then
        if [ ! -f "$D/state.ext4" ]; then
            truncate -s "$(value "$F" state_mb)M" "$D/state.ext4"
            ${A36_MKE2FS:-/system/bin/mke2fs} -q -t ext4 -F "$D/state.ext4" || { rm -f "$D/state.ext4"; fail 'cannot format state'; }
        fi
        set -- "$@" --state-image "$D/state.ext4"
    else set -- "$@" --upper "$D/writable"; fi
    case "$NETWORK" in
        host) set -- "$@" --net host;;
        none) set -- "$@" --net none;;
        nat) set -- "$@" --net new --net-setup "$SH '$NET' attach '$ID' \"\$1\"";;
    esac
    # Copy a current resolver snapshot into the owned state, replacing any guest resolv.conf link.
    refresh_dns
    : > "$D/run/resolv.conf"
    write_resolver
    set -- "$@" --bind "$D/run/resolv.conf:/etc/resolv.conf:ro"
    if [ "$KIND" = sysv ]; then set -- "$@" --stop-exec '/sbin/shutdown -h now'; fi
    command=$(value "$F" command)
    if [ -n "$command" ]; then set -- "$@" -- /bin/sh -c "$command"; else set -- "$@" --; fi
    A36_HISTORY_CAUSE=system_start_failed
    if "$@"; then :; else
        [ "$NETWORK" != nat ] || "$SH" "$NET" detach "$ID" || :
        cleanup_cg; return 1
    fi
    trap - EXIT
    status_one "$ID"
    publish_one "$ID" || :
)
status_one() {
    load "$1"
    if alive; then cat "$D/run/state"; elif init_alive; then
        printf 'format=1\nid=%s\nstatus=orphaned\npid=%s\nprocess_start=%s\nerror=supervisor exited; stop required\n' "$ID" "$INIT_PID" "$INIT_START"
    else
        printf 'format=1\nid=%s\nstatus=stopped\n' "$ID"
        [ ! -f "$D/run/state" ] || sed -n '/^error=/p;/^exit=/p' "$D/run/state"
    fi
    pids_enforced=0
    [ ! -f "$CG/$ID/pids.max" ] || pids_enforced=1
    [ ! -f "$CG/pids/$ID/pids.max" ] || pids_enforced=1
    printf 'pids_enforced=%s\n' "$pids_enforced"
    printf 'memory_mb=%s\ncpu_shares=%s\npids_limit=%s\nautostart=%s\n' "$MEM" "$CPU" "$PIDS" "$(value "$F" autostart)"
    printf 'cpu_percent=%s\n' "$CPU_PERCENT"
}
publish_one() (
    valid_id "$1"
    mkdir -p "$BASE/public-locks"
    exec 8>"$BASE/public-locks/$1.lock"
    flock -n 8 8>&8 || return 0
    load "$1"
    local public temporary observed address snapshot previous
    public=$BASE/public
    snapshot=$(status_one "$ID") || return 1
    if ! printf '%s\n' "$snapshot" | grep -q '^boot='; then snapshot="$snapshot
boot=$(cat /proc/sys/kernel/random/boot_id)"; fi
    address=$(cat "$D/run/address" 2>/dev/null || :)
    case "$address" in *[!0-9.]*|'') address=;; esac
    snapshot="$snapshot
network=$NETWORK
address=$address"
    # Stopped state is stable for this boot, not a ten-second heartbeat. Avoid
    # mktemp/rename and flash writes when it and its settings are unchanged.
    case "$snapshot" in *'status=stopped'*)
      previous=$(sed '/^observed_elapsed_ms=/d' "$public/$ID.status" 2>/dev/null || :)
      [ "$snapshot" != "$previous" ] || return 0;;
    esac
    mkdir -p "$public"; chmod 755 "$public"
    observed=$("$NS" uptime-ms) || return 1
    temporary=$(mktemp "$public/.$ID.XXXXXX") || return 1
    printf '%s\nobserved_elapsed_ms=%s\n' "$snapshot" "$observed" > "$temporary"
    chmod 644 "$temporary" && mv "$temporary" "$public/$ID.status"
)

stop_one() {
    load "$1"
    if alive; then
        kill -TERM "$SUP"
        count=0
        while alive; do
            count=$((count + 1)); [ "$count" -le "$((TIMEOUT + 12))" ] || fail 'supervisor did not release container'
            sleep 1
        done
    fi
    if init_alive; then
        # Recover an init whose outside supervisor crashed. Its namespace still owns all mounts.
        kind=$(value "$D/run/state" init)
        case "$kind" in systemd) sig=37;; procd|openrc|busybox) sig=12;; *) sig=15;; esac
        kill -"$sig" "$INIT_PID" || :
        count=0
        while init_alive; do
            count=$((count + 1))
            if [ "$count" = "$TIMEOUT" ]; then kill -KILL "$INIT_PID" || :; fi
            [ "$count" -le "$((TIMEOUT+10))" ] || fail 'orphaned namespace still owns storage'
            sleep 1
        done
    fi
    [ "$NETWORK" != nat ] || "$SH" "$NET" detach "$ID" || return 1
    cleanup_cg
    publish_one "$ID" || :
    for escaped in "${A36_ESCAPE_CGROUP:-}" "${A36_ESCAPE_MEMCG:-}"; do
        [ -z "$escaped" ] || rmdir "$escaped/$ID" 2>/dev/null || :
    done
}
enter_one() {
    load "$1"; shift; alive || fail 'container is stopped'
    pid=$(value "$D/run/state" pid); start=$(value "$D/run/state" process_start)
    set -- -- "$@"
    [ "$NETWORK" != host ] || set -- --host-net "$@"
    if [ -f "$CG/cgroup.controllers" ]; then
        mkdir -p "$CG/$ID/a36-exec"
        set -- --cgroup "$CG/$ID/a36-exec" "$@"
    else
        if [ -n "$CG2_ANCHOR" ]; then
            mkdir -p "$CG2_ANCHOR/$ID/a36-exec"
            set -- --cgroup "$CG2_ANCHOR/$ID/a36-exec" "$@"
        fi
        set -- --cgroup "$CG/memory/$ID" --cgroup "$CG/cpu/$ID" "$@"
        [ ! -d "$CG/pids/$ID" ] || set -- --cgroup "$CG/pids/$ID" "$@"
    fi
    "$NS" enter --pid "$pid" --start "$start" "$@"
}
create_one() {
    [ "$#" -ge 2 ] || fail 'create ID SOURCE [dir|tar|ext4|erofs|squashfs|btrfs|descriptor]'
    admission_ready || fail 'storage is being released'
    if [ -x /system/bin/getprop ]; then
        case "$(/system/bin/getprop sys.andr36oid.subsystem.prestage_block)" in
            ''|0) :;; *) fail 'storage is being released';;
        esac
    fi
    valid_id "$1"; ID=$1; source=$2; type=${3:-auto}
    case "$source" in *"'"*|*'
'*|*:*|*,*) fail 'unsupported source path characters';; esac
    source=$(realpath "$source") || fail 'source is missing'
    [ ! -e "$BASE/containers/$ID" ] || fail 'container already exists'
    if [ "$type" = auto ]; then
        if [ -d "$source" ]; then type=dir; else
            type=$("$NS" probe "$source")
            if [ "$type" = unknown ]; then case "$source" in *.tar|*.tar.gz|*.tgz|*.tar.xz|*.txz) type=tar;; *) fail 'unknown root format';; esac; fi
        fi
    fi
    D=$BASE/containers/.creating-$ID; mkdir "$D" || fail 'create already in progress'
    trap 'rm -rf "$D"' EXIT
    trap 'exit 125' HUP INT TERM
    mkdir "$D/writable" "$D/run"
    state=directory
    # State is owned on /data by default. FAT-like descriptor stores need an ext4 image.
    fs=$(stat -f -c %T "$D")
    sourcefs=$(stat -f -c %T "$source")
    case "$fs:$sourcefs" in *fat*|*FAT*|*exfat*|*fuseblk*|*msdos*) state=image;; esac
    # A tar import is materialized on the Linux descriptor store.
    if [ "$type" = tar ]; then
        case "$fs" in *fat*|*FAT*|exfat|fuseblk|msdos) :;; *) state=directory;; esac
    fi
    imported=
    if [ "$type" = descriptor ]; then
        imported=$source
        # Import a runner descriptor as data. The imported id is ignored; state is always fresh.
        [ "$(value "$source" format)" = 1 ] || fail 'unsupported descriptor format'
        root=$(value "$source" root); type=$(value "$source" root_type)
        if [ -z "$root" ]; then
            root=$("$NS" unhex "$(value "$source" source_path_hex)")
            if [ -d "$root" ]; then type=dir; else
                type=$("$NS" probe "$root")
                if [ "$type" = unknown ]; then case "$root" in *.tar|*.tar.gz|*.tgz|*.tar.xz|*.txz) type=tar;; esac; fi
            fi
        fi
        case "$type" in dir|tar|ext4|erofs|squashfs|btrfs) :;; *) fail 'invalid descriptor root type';; esac
        source=$(realpath "$root")
    fi
    sourcefs=$(stat -f -c %T "$source")
    case "$sourcefs" in *fat*|*FAT*|exfat|fuseblk|msdos) state=image;; esac
    origin=$source
    if [ "$type" = tar ]; then
        # The imported lower is materialized in the Linux store, even if the
        # compressed source itself is on a FAT card.
        case "$fs" in *fat*|*FAT*|exfat|fuseblk|msdos) :;; *) state=directory;; esac
    fi
    if [ "$type" = tar ]; then
        [ "$state" = directory ] || fail 'tar roots require a Linux descriptor store; use /data'
        mkdir "$D/root"
        case "$source" in
            *.tar.gz|*.tgz) gzip -dc "$source" > /dev/null; gzip -dc "$source" | "$NS" extract "$D/root";;
            *.tar.xz|*.txz)
                decoder=${A36_UNXZ:-}
                [ -n "$decoder" ] || decoder=$(command -v unxz || command -v xz || :)
                [ -n "$decoder" ] && [ -x "$decoder" ] || fail 'XZ decompression is unavailable; use a .tar or .tar.gz root'
                "$decoder" -t "$source"; "$decoder" -dc "$source" | "$NS" extract "$D/root";;
            *) "$NS" extract "$D/root" < "$source";;
        esac
        source=$BASE/containers/$ID/root; type=dir
    fi
    case "$type" in dir|ext4|erofs|squashfs|btrfs) :;; *) fail 'unsupported root type';; esac
    # Internal snapshots remove the running guest's dependency on vold's public card mounts.
    # The source stays untouched. Tar roots were already imported into the owned directory.
    if [ "$source" != "$BASE/containers/$ID/root" ]; then
        if [ "$type" = dir ]; then
            case "$D/" in "$source/"*) fail 'source contains the container store';; esac
            set -- $(du -sk "$source"); need=$1
        else need=$("$NS" size-kb "$source"); fi
        free=$(df -Pk "$D" | { read -r header; read -r device blocks used available rest; printf '%s' "$available"; })
        [ -n "$free" ] && [ "$free" -ge "$((need+65536))" ] || fail 'not enough space for private root snapshot'
        if [ "$type" = dir ]; then
            mkdir "$D/root"
            tar -C "$source" -cf - . | "$NS" extract "$D/root"
            source=$BASE/containers/$ID/root
        else
            cp "$source" "$D/root.img"
            source=$BASE/containers/$ID/root.img
        fi
    fi
    printf 'format=1\nid=%s\nroot=%s\nroot_type=%s\nstate=%s\nstate_mb=512\ninit=auto\nnetwork=none\nmemory_mb=256\ncpu_shares=256\npids=256\nstop_seconds=20\nautostart=0\ndns=android\ncommand=\nsystem=other\nversion=\nname=%s\nkind=background\n' "$ID" "$source" "$type" "$state" "$ID" > "$D/descriptor"
    printf 'origin=%s\ncpu_percent=50\n' "$origin" >> "$D/descriptor"
    chmod 755 "$D" "$D/run"
    mv "$D" "$BASE/containers/$ID"
    D=$BASE/containers/$ID
    trap 'rm -rf "$D"' EXIT
    trap 'exit 125' HUP INT TERM
    if [ -n "$imported" ]; then
        for key in memory_mb cpu_percent cpu_shares pids stop_seconds init network name system version command; do
            val=$(value "$imported" "$key"); [ -z "$val" ] || set_one "$ID" "$key" "$val"
        done
        val=$(value "$imported" boot); [ "$val" != 1 ] || set_one "$ID" autostart 1
    fi
    trap - EXIT HUP INT TERM
    printf 'id=%s\nstatus=created\n' "$ID"
}
set_one() {
    [ "$#" = 3 ] || fail 'set ID FIELD VALUE'; load "$1"
    key=$2; val=$3
    case "$key" in autostart|name|system|version) :;; *)
        if alive || init_alive; then fail 'stop the container before changing settings'; fi;;
    esac
    case "$val" in *'
'*) fail 'newline in value';; esac
    case "$key" in
        memory_mb) case "$val" in ''|*[!0-9]*) fail 'invalid memory';; esac; [ "$val" -ge 16 ] && [ "$val" -le 768 ] || fail 'memory must be 16 through 768 MB';;
        cpu_shares) case "$val" in ''|*[!0-9]*) fail 'invalid shares';; esac; [ "$val" -ge 2 ] && [ "$val" -le 10240 ] || fail 'invalid shares';;
        cpu_percent) case "$val" in 10|25|50|100|200) :;; *) fail 'invalid CPU time limit';; esac;;
        pids|state_mb|stop_seconds) case "$val" in ''|*[!0-9]*) fail 'invalid number';; esac; [ "$val" -ge 1 ] && [ "$val" -le 2048 ] || fail 'invalid number'; [ "$key" != state_mb ] || [ ! -f "$D/state.ext4" ] || fail 'state image already exists'; [ "$key" != stop_seconds ] || [ "$val" -le 25 ] || fail 'stop limit must fit the storage release deadline';;
        init) case "$val" in auto|systemd|procd|openrc|busybox|sysv|command) :;; *) fail 'invalid init';; esac;;
        network) case "$val" in host|nat|none) :;; *) fail 'invalid network';; esac;;
        autostart) case "$val" in 0|1) :;; *) fail 'invalid autostart';; esac;;
        state) case "$val" in image|directory) :;; *) fail 'invalid state';; esac; [ ! -f "$D/state.ext4" ] && [ ! -d "$D/writable/upper" ] || fail 'state already exists';;
        dns) case "$val" in android) :;; ''|*[!0-9.]*) fail 'DNS must be Android or an IPv4 address';; esac; put "$F" dns_mode custom;;
        command|name|system|version) :;;
        *) fail 'field cannot be changed';;
    esac
    put "$F" "$key" "$val"
}
[ "$(id -u)" = 0 ] || fail 'root broker required'
mkdir -p "$BASE/containers" "$LOCKS"; chmod 755 "$BASE" "$BASE/containers"
[ "$#" -gt 0 ] || fail 'create|start|stop|stop-all|status|list|shell|exec|remove|set|logs|boot|serve'
case "$1" in
    _locked) shift;;
    create)
        [ "$#" -ge 3 ] || fail 'create ID SOURCE [TYPE]'
        valid_id "$2"
        exec "$NS" importing "$BASE/import.lock" "$STORAGE_LOCK" "$BASE/manage.lock" "$BASE/import.epoch" "$BASE/containers/.creating-$2" -- "$SH" "$SELF" _locked "$@";;
    cancel-imports|drain)
        epoch=$(mktemp "$BASE/.import-epoch.XXXXXX")
        printf '%s\n' "$$" > "$epoch"
        mv -f "$epoch" "$BASE/import.epoch"
        [ "$1" != drain ] || mark_draining
        # Wait only for imports, never for unrelated running guests.
        "$NS" locked "$BASE/import.lock" -- "$SH" -c ':'
        [ "$1" != cancel-imports ] || exit 0
        exec "$NS" locked "$BASE/manage.lock" -- "$SH" "$SELF" _locked "$@";;
    status|list|shell|exec|logs|serve|net-refresh|net-save|publish) :;;
    *) exec "$NS" locked "$BASE/manage.lock" -- "$SH" "$SELF" _locked "$@";;
esac
cmd=$1; shift
case "$cmd" in
    serve)
        trap '"$SH" "$SELF" stop-all; exit' TERM INT HUP
        "$SH" "$SELF" boot
        # Stopped, installed containers do not need the live network cadence.
        serve_boot=$(cat /proc/sys/kernel/random/boot_id)
        while :; do
            # No container installed and no network hand-back pending: nothing reads
            # the resolver snapshot or the routes, so wait here without refreshing.
            # A refresh costs about 0.5 s of CPU (a dozen processes and a dumpsys
            # connectivity), about 4 % of one core around the clock on the R36 Ultra.
            while [ ! -f "$BASE/network-return" ]; do
                installed=0
                for f in "$BASE"/containers/*/descriptor; do
                    [ -f "$f" ] || continue
                    installed=1; break
                done
                [ "$installed" = 0 ] || break
                if [ -x /system/bin/setprop ]; then
                    # about 1.8 MB on a console without containers; supervise() starts it again
                    /system/bin/setprop ctl.stop andr36oid-background
                    exit 0
                fi
                sleep 15 &
                wait $! || :
            done
            busy=0
            [ ! -f "$BASE/network-return" ] || busy=1
            for f in "$BASE"/containers/*/run/state; do
                [ -f "$f" ] || continue
                state_boot=; state_status=
                while IFS='=' read -r key val; do
                    case "$key" in boot) state_boot=$val;; status) state_status=$val;; esac
                done < "$f"
                [ "$state_boot" = "$serve_boot" ] || continue
                case "$state_status" in starting|running|stopping|orphaned) busy=1; break;; esac
            done
            "$SH" "$SELF" net-refresh || :
            if [ "$busy" = 1 ]; then sleep 3 & else sleep 15 & fi
            wait $! || :
        done
        ;;
    net-save) "$SH" "$NET" save-return; [ ! -f "$BASE/network-return" ] || supervise;;
    net-refresh)
        "$SH" "$NET" refresh-return || :
        # The resolver snapshot (a dumpsys connectivity) and the route signature are
        # only read for a container that is processed below. When every container is
        # stopped and unchanged, skip both; starting a container takes its own snapshot.
        signature=; network_ready=0
        for f in "$BASE"/containers/*/descriptor; do
            [ -f "$f" ] || continue
            # Unchanged stopped snapshots need neither a heartbeat nor a
            # per-container subprocess tree on each network poll.
            cached_id=${f%/descriptor}; cached_id=${cached_id##*/}
            cached=$BASE/public/$cached_id.status
            if [ -f "$cached" ] && [ ! "$f" -nt "$cached" ] &&
               [ ! "$BASE/containers/$cached_id/run/state" -nt "$cached" ]; then
                cached_stopped=0;cached_boot=
                while IFS='=' read -r key val; do
                    case "$key" in status) [ "$val" != stopped ] || cached_stopped=1;;boot) cached_boot=$val;;esac
                done < "$cached"
                current_boot=$(cat /proc/sys/kernel/random/boot_id)
                [ "$cached_stopped:$cached_boot" != "1:$current_boot" ] || continue
            fi
            if [ "$network_ready" = 0 ]; then
                refresh_dns || :
                signature=$( { if [ "${A36_NETWORK_BACKEND:-android}" = android ]; then pidof netd || :; /system/bin/getprop sys.andr36oid.subsystem.direct; fi; ip -4 rule show; ip -4 route show table all; } | cksum )
                network_ready=1
            fi
            ( load "$cached_id"
              publish_one "$ID" || :
              alive || exit 0
              write_resolver
              [ "$NETWORK" = nat ] || exit 0
              previous=$(cat "$D/run/network.signature" 2>/dev/null || :)
              status=
              [ ! -f "$D/run/network-status" ] || read -r status < "$D/run/network-status" || :
              if [ "$previous" != "$signature" ] || [ "$status" = retry ]; then
                  "$SH" "$NET" reapply "$ID" && printf '%s\n' "$signature" > "$D/run/network.signature"
              fi ) || :
        done
        ;;
    drain) [ -f "$BASE/draining" ] || mark_draining; "$SH" "$SELF" _locked stop-all;;
    resume) rm -f "$BASE/draining"; "$SH" "$SELF" _locked boot;;
    create) create_one "$@"; supervise;;
    start) supervise; start_one "$@";;
    stop) stop_one "$@";;
    status) status_one "$@";;
    publish) publish_one "$@";;
    list) printf 'id\tstatus\tinit\tnetwork\tmemory_mb\tautostart\n'; for f in "$BASE"/containers/*/descriptor; do [ -f "$f" ] || continue; id=$(value "$f" id); load "$id"; s=stopped; if alive; then s=running; elif init_alive; then s=orphaned; fi; printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$ID" "$s" "$KIND" "$NETWORK" "$MEM" "$(value "$F" autostart)"; done;;
    exec) enter_one "$@";;
    shell) enter_one "$1" /bin/sh;;
    set) set_one "$@";;
    logs) load "$1"; tail -n "${2:-100}" "$D/run/console.log";;
    remove) load "$1"; if alive || init_alive; then fail 'container is running'; fi; cleanup_cg
        mkdir -p "$BASE/public-locks"
        exec 8>"$BASE/public-locks/$ID.lock"
        flock 8 8>&8 || fail 'cannot lock status publication'
        rm -rf "$D"
        rm -f "$BASE/public/$ID.status";;
    stop-all) result=0; jobs=""; for f in "$BASE"/containers/*/descriptor; do [ -f "$f" ] || continue; id=$(value "$f" id); (stop_one "$id") & jobs="$jobs $!"; done; for job in $jobs; do wait "$job" || result=1; done; exit "$result";;
    boot) admission_ready || exit 0; for f in "$BASE"/containers/*/descriptor; do [ -f "$f" ] || continue; if [ "$(value "$f" autostart)" = 1 ]; then A36_HISTORY_TRIGGER=boot start_one "$(value "$f" id)" || :; fi; done;;
    *) fail 'unknown operation';;
esac
