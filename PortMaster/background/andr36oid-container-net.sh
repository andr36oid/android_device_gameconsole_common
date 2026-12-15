#!/system/bin/sh
set -eu
umask 077
BASE=${A36_CONTAINER_HOME:-/data/misc/andr36oid-containers}
NS=${A36_NSRUN:-/system/bin/andr36oid-nsrun}
BACKEND=${A36_NETWORK_BACKEND:-android}
fail() { echo "container network: $*" >&2; exit 1; }
# Host tests must enter a scratch network namespace first. Never operate in the caller's real network.
case "$BACKEND" in
    android) [ -x /system/bin/ndc ] && [ -x /system/bin/getprop ] || fail 'Android netd is unavailable';;
    scratch) [ -n "${A36_REAL_NETNS:-}" ] && [ "$(readlink /proc/self/ns/net)" != "$A36_REAL_NETNS" ] || fail 'scratch network namespace required';;
    *) fail 'unknown backend';;
esac
# The manager and netd init trigger may reconcile concurrently. Serialize only
# these owned network transactions, independently of lifecycle admission.
if [ "${1:-}" != _locked ]; then
    exec "$NS" locked "$BASE/network.lock" -- "${A36_HOST_SH:-/system/bin/sh}" "$0" _locked "$@"
fi
shift
ndc_call() {
    local answer
    answer=$(timeout -k 1 5 "$NS" as-uid 1000 1000 -- /system/bin/ndc "$@") || return 1
    # The dispatcher often returns zero even when Binder failed. Check its protocol reply.
    case "$answer" in 200\ *) return 0;; *) echo "$answer" >&2; return 1;; esac
}
default_table() {
    ip -4 rule show | while read -r priority rest; do
        [ "$priority" = 22000: ] || continue
        set -- $rest
        while [ "$#" -gt 1 ]; do
            if [ "$1" = lookup ]; then printf '%s\n' "$2"; return 0; fi
            shift
        done
    done
}
save_return_route() {
    local table temporary up ignored boot
    table=$(default_table)
    [ -n "$table" ] || table=main
    case "$table" in ''|*[!a-zA-Z0-9_.-]*) return 1;; esac
    ip -4 route show table "$table" | grep -q '^default ' || return 1
    read -r up ignored < /proc/uptime;up=${up%%.*}
    boot=$(cat /proc/sys/kernel/random/boot_id)
    temporary=$(mktemp "$BASE/.network-return.XXXXXX") || return 1
    printf '%s %s %s\n' "$boot" "$((up+120))" "$table" > "$temporary" &&
        mv -f "$temporary" "$BASE/network-return" || return 1
    if [ -f "$BASE/android-resolv.conf" ]; then
        cp "$BASE/android-resolv.conf" "$BASE/network-return.dns"
    fi
}
refresh_return_route() {
    local boot deadline table current up ignored active
    [ -f "$BASE/network-return" ] || return 0
    read -r boot deadline table < "$BASE/network-return" || return 0
    case "$deadline:$table" in *[!a-zA-Z0-9_.:-]*|:*) return 0;; esac
    case "$deadline" in ''|*[!0-9]*) return 0;; esac
    current=$(cat /proc/sys/kernel/random/boot_id)
    [ "$boot" = "$current" ] || { rm -f "$BASE/network-return" "$BASE/network-return.dns";return 0; }
    read -r up ignored < /proc/uptime;up=${up%%.*}
    active=$(default_table)
    if [ "$up" -ge "$deadline" ] ||
       { [ -n "$active" ] && ip -4 route show table "$active" | grep -q '^default '; }; then
        ip -4 rule del priority 23001 iif lo uidrange 0-2000 lookup "$table" 2>/dev/null || :
        [ "$up" -lt "$deadline" ] || rm -f "$BASE/network-return" "$BASE/network-return.dns"
        return 0
    fi
    # netd's unreachable rule otherwise blocks native adbd/ICMP replies until
    # ConnectivityService finishes. Apps keep their normal Android policy.
    ip -4 rule show | grep -q '^23001:.*uidrange 0-2000' && return 0
    ip -4 rule add priority 23001 iif lo uidrange 0-2000 lookup "$table"
}
case "${1:-}" in
    save-return) save_return_route;exit $?;;
    refresh-return) refresh_return_route;exit $?;;
esac

load() {
    ID=$1; case "$ID" in ''|*[!a-zA-Z0-9_-]*) fail 'bad id';; esac
    D=$BASE/containers/$ID; [ -f "$D/descriptor" ] || fail 'missing descriptor'
    set -- $(printf '%s' "$ID" | cksum)
    HASH=$(printf '%08x' "$1")
    # mksh arithmetic is signed 32-bit even on 64-bit builds. Reduce the
    # decimal checksum a digit at a time instead of overflowing its value.
    digits=$1; N=0
    while [ -n "$digits" ]; do
        rest=${digits#?}; digit=${digits%"$rest"}
        N=$(( (N * 10 + digit) % 200 )); digits=$rest
    done
    N=$((N + 20))
    V=a36${HASH}; PEER=p${HASH}; SUB=172.30.$N.0/30; GW=172.30.$N.1; ADDR=172.30.$N.2
    mkdir -p "$D/run"
}
upstream() {
    if [ "$BACKEND" = scratch ]; then printf '%s\n' "${A36_SCRATCH_UPLINK:-up0}"; return; fi
    # Android's main table is not its uplink. Follow netd's DEFAULT_NETWORK rule (22000).
    table=$(ip -4 rule show | while read -r priority rest; do
        [ "$priority" = 22000: ] || continue
        set -- $rest
        while [ "$#" -gt 1 ]; do
            if [ "$1" = lookup ]; then printf '%s\n' "$2"; exit 0; fi
            shift
        done
    done)
    if [ -n "$table" ]; then
        selected=$(ip -4 route show table "$table" | route_interface)
        [ -z "$selected" ] || { printf '%s\n' "$selected"; return 0; }
    fi
    # netd restarts before ConnectivityService rebuilds priority 22000. Routes
    # and a healthy link can already exist. Reuse only this guest's last uplink,
    # never a disconnected interface or another container's veth.
    retained=$(cat "$D/run/uplink" 2>/dev/null || :)
    if [ -z "$retained" ]; then retained=wlan0; fi
    case "$retained" in ''|*[!a-zA-Z0-9_.-]*|a36*|p????????) return 1;; esac
    [ "$(cat "/sys/class/net/$retained/carrier" 2>/dev/null)" = 1 ] || return 1
    ip -4 addr show dev "$retained" | grep -q 'inet ' || return 1
    ip -4 route show table all | grep -E "^default .* dev $retained( |$)" >/dev/null || return 1
    printf '%s\n' "$retained"
}
route_interface() {
    while read -r first rest; do
        [ "$first" = default ] || continue
        set -- $rest
        while [ "$#" -gt 1 ]; do
            if [ "$1" = dev ]; then printf '%s\n' "$2"; return 0; fi
            shift
        done
    done
    return 1
}
retained_route_table() {
    ip -4 route show table all | while read -r first rest; do
        [ "$first" = default ] || continue
        set -- $rest; route_dev=; route_table=main
        while [ "$#" -gt 1 ]; do
            case "$1" in dev) route_dev=$2;; table) route_table=$2;; esac
            shift
        done
        [ "$route_dev" = "$up" ] || continue
        case "$route_table" in ''|*[!a-zA-Z0-9_.-]*) continue;; esac
        printf '%s\n' "$route_table"; return 0
    done
}
# Android's netd service must never be started by a direct guest: its onrestart
# actions start zygote. Native NAT uses only exact owned iptables rules and the
# kernel's existing main table. It never changes native IPv4/IPv6 policy rules.
network_owner() {
    if [ "$BACKEND" = scratch ]; then echo scratch; return; fi
    direct=$(/system/bin/getprop sys.andr36oid.subsystem.direct)
    allowed=$(/system/bin/getprop sys.andr36oid.framework.allowed)
    netd=$(/system/bin/getprop init.svc.netd)
    if [ "$direct:$allowed" = 1:0 ]; then
        case "$netd" in ''|stopped|disabled) echo native; return;; esac
    elif [ "$direct:$allowed:$netd" = 0:1:running ]; then
        echo android; return
    fi
    echo waiting
}
native_upstream() {
    selected=$(ip -4 route show table main | route_interface) || return 1
    case "$selected" in ''|*[!a-zA-Z0-9_.-]*|a36*|p????????) return 1;; esac
    [ "$(cat "/sys/class/net/$selected/carrier" 2>/dev/null)" = 1 ] || return 1
    ip -4 addr show dev "$selected" | grep -q 'inet ' || return 1
    printf '%s\n' "$selected"
}
ipt() { timeout -k 1 2 iptables -w 1 "$@"; }
native_pair_remove() {
    [ -n "$1" ] || return 0
    ipt -D FORWARD -i "$V" -o "$1" -j ACCEPT 2>/dev/null || :
    ipt -D FORWARD -i "$1" -o "$V" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || :
    ipt -t nat -D POSTROUTING -s "$SUB" -o "$1" -j MASQUERADE 2>/dev/null || :
}
native_forward_acquire() {
    local boot original prior temporary
    boot=$(cat /proc/sys/kernel/random/boot_id)
    [ ! -e "$BASE/native-forward" ] || [ -f "$BASE/native-forward" ] || return 1
    if [ -f "$BASE/native-forward" ]; then
        read -r prior original < "$BASE/native-forward" || return 1
        if [ "$prior" != "$boot" ]; then rm -f "$BASE/native-forward"; fi
    fi
    if [ ! -f "$BASE/native-forward" ]; then
        original=$(cat /proc/sys/net/ipv4/ip_forward) || return 1
        case "$original" in 0|1) :;; *) return 1;; esac
        temporary=$(mktemp "$BASE/.native-forward.XXXXXX") || return 1
        if ! { printf '%s %s\n' "$boot" "$original" > "$temporary" &&
               mv -f "$temporary" "$BASE/native-forward"; }; then
            rm -f "$temporary"; return 1
        fi
    fi
    [ "$(network_owner)" = native ] || return 1
    [ "$(cat /proc/sys/net/ipv4/ip_forward)" = 1 ] ||
        printf '1\n' > /proc/sys/net/ipv4/ip_forward
}
native_forward_release() {
    local boot prior original f owner old_boot old_up
    [ -f "$BASE/native-forward" ] || return 0
    boot=$(cat /proc/sys/kernel/random/boot_id)
    read -r prior original < "$BASE/native-forward" || return 0
    [ "$prior" = "$boot" ] || { rm -f "$BASE/native-forward"; return 0; }
    for f in "$BASE"/containers/*/run/network-owner; do
        [ -f "$f" ] || continue
        read -r old_boot owner old_up < "$f" || continue
        [ "$old_boot:$owner" != "$boot:native" ] || return 0
    done
    owner=$(network_owner)
    if [ "$owner" = native ]; then
        case "$original" in 0|1) :;; *) return 0;; esac
        [ "$(cat /proc/sys/net/ipv4/ip_forward)" != 1 ] ||
            printf '%s\n' "$original" > /proc/sys/net/ipv4/ip_forward || return 0
    elif [ "$owner" = waiting ]; then
        # Never turn off forwarding underneath a starting Android netd.
        return 0
    fi
    rm -f "$BASE/native-forward"
}
load_pair() {
    old=$(cat "$D/run/uplink" 2>/dev/null || :)
    previous=; old_boot=; old_up=
    boot=$(cat /proc/sys/kernel/random/boot_id)
    if [ -f "$D/run/network-owner" ]; then
        read -r old_boot previous old_up < "$D/run/network-owner" || previous=
        [ "$old_boot" = "$boot" ] || previous=
    elif [ "$BACKEND" = scratch ]; then previous=scratch
    elif [ "$(network_owner)" = android ]; then
        # Existing C11 Android records predate the owner field.
        previous=android
    fi
    case "$old" in *[!a-zA-Z0-9_.-]*) old=;; esac
}
pair_remove() {
    # Only our veth's route/rules are removed. Never flush a shared chain.
    case "$previous" in
    native) native_pair_remove "$1";;
    android)
        ip -4 rule del priority 17999 iif "$V" 2>/dev/null || :
        if [ "$(network_owner)" = android ]; then
            if [ -n "$1" ]; then
                ndc_call nat disable "$V" "$1" 1 || :
                ndc_call ipfwd remove "$V" "$1" || :
            fi
            ndc_call network route remove local "$V" "$SUB" 2>/dev/null || :
            ndc_call network interface remove local "$V" 2>/dev/null || :
            ndc_call ipfwd disable "andr36oid-$ID" 2>/dev/null || :
        fi;;
    scratch)
        ip rule del priority 18000 iif "$V" table 100 2>/dev/null || :
        native_pair_remove "$1";;
    esac
}
forget_pair() {
    rm -f "$D/run/uplink" "$D/run/network-owner"
    native_forward_release
}
offline() {
    pair_remove "$old"
    forget_pair
    printf '%s\n' "${1:-offline}" > "$D/run/network-status"
    return 0
}
publish_pair() {
    local temporary boot
    boot=$(cat /proc/sys/kernel/random/boot_id)
    temporary=$(mktemp "$D/run/.network-owner.XXXXXX") || return 1
    if ! { printf '%s %s %s\n' "$boot" "$owner" "$up" > "$temporary" &&
           mv -f "$temporary" "$D/run/network-owner" &&
           printf '%s\n' "$up" > "$D/run/uplink"; }; then
        rm -f "$temporary"; return 1
    fi
}
apply_native() {
    native_forward_acquire || return 1
    ipt -C FORWARD -i "$V" -o "$up" -j ACCEPT 2>/dev/null ||
        ipt -I FORWARD 1 -i "$V" -o "$up" -j ACCEPT || return 1
    ipt -C FORWARD -i "$up" -o "$V" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null ||
        ipt -I FORWARD 1 -i "$up" -o "$V" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT || return 1
    ipt -t nat -C POSTROUTING -s "$SUB" -o "$up" -j MASQUERADE 2>/dev/null ||
        ipt -t nat -A POSTROUTING -s "$SUB" -o "$up" -j MASQUERADE || return 1
    # If Android began taking ownership during setup, undo only this pair.
    [ "$(network_owner)" = native ]
}
apply_android() {
    ndc_call network interface add local "$V" || return 1
    ndc_call network route remove local "$V" "$SUB" 2>/dev/null || :
    ndc_call network route add local "$V" "$SUB" || return 1
    ndc_call ipfwd enable "andr36oid-$ID" || return 1
    ndc_call ipfwd remove "$V" "$up" 2>/dev/null || :
    ndc_call ipfwd add "$V" "$up" || return 1
    ndc_call nat enable "$V" "$up" 1 || return 1
    ip -4 rule del priority 17999 iif "$V" 2>/dev/null || :
    if ! ip -4 rule show | grep -q '^22000:'; then
        retained_table=$(retained_route_table)
        [ -z "$retained_table" ] ||
            ip -4 rule add priority 17999 iif "$V" lookup "$retained_table" || return 1
    fi
    [ "$(network_owner)" = android ]
}
reapply() {
    load_pair
    owner=$(network_owner)
    case "$owner" in
        native) up=$(native_upstream || :);;
        android|scratch) up=$(upstream || :);;
        *) up=;;
    esac
    if [ -z "$up" ]; then offline; return 0; fi
    if [ "$previous:$old" != "$owner:$up" ]; then
        pair_remove "$old"; forget_pair
    fi
    # Publish ownership before touching rules, so every partial failure has an
    # exact cleanup description. Offline is a successful container start.
    if ! publish_pair; then offline retry; return 0; fi
    previous=$owner; old=$up
    case "$owner" in
    native) apply_native || { offline retry; return 0; };;
    android) apply_android || { offline retry; return 0; };;
    scratch)
        pair_remove "$up"
        ip rule add priority 18000 iif "$V" table 100
        ipt -I FORWARD 1 -i "$V" -o "$up" -j ACCEPT
        ipt -I FORWARD 1 -i "$up" -o "$V" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
        ipt -t nat -A POSTROUTING -s "$SUB" -o "$up" -j MASQUERADE;;
    esac
    printf 'online\n' > "$D/run/network-status"
}

[ "$#" -ge 2 ] || fail 'attach|reapply|detach ID [PID]'
action=$1; load "$2"
case "$action" in
attach)
    [ "$#" = 3 ] || fail 'missing container pid'; pid=$3
    # Refuse a subnet collision with another container; Android's pre-existing conflicting routes are also refused.
    for f in "$BASE"/containers/*/run/address; do
        [ -f "$f" ] || continue
        [ "$f" = "$D/run/address" ] || [ "$(cat "$f")" != "$ADDR" ] || fail 'subnet collision; choose another id'
    done
    ip link show "$V" >/dev/null 2>&1 && fail 'veth already exists'
    if ip -4 route show table all | grep -F "$SUB " >/dev/null; then fail 'subnet already routed'; fi
    ip link add "$V" type veth peer name "$PEER"
    trap 'ip link del "$V" 2>/dev/null || :' EXIT HUP INT TERM
    ip addr add "$GW/30" dev "$V"; ip link set "$V" up
    ip link set "$PEER" netns "$pid"
    "$NS" enter --pid "$pid" --ns net -- ip link set "$PEER" name eth0
    "$NS" enter --pid "$pid" --ns net -- ip addr add "$ADDR/30" dev eth0
    "$NS" enter --pid "$pid" --ns net -- ip link set eth0 up
    "$NS" enter --pid "$pid" --ns net -- ip route add default via "$GW"
    printf '%s\n' "$ADDR" > "$D/run/address"; chmod 644 "$D/run/address"
    reapply
    trap - EXIT HUP INT TERM
    ;;
reapply) ip link show "$V" >/dev/null 2>&1 || exit 0; reapply;;
detach)
    load_pair
    pair_remove "$old"
    forget_pair
    ip link del "$V" 2>/dev/null || :
    rm -f "$D/run/address" "$D/run/network.signature"
    echo stopped > "$D/run/network-status"
    ;;
*) fail 'unknown network operation';;
esac
