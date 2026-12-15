#!/system/bin/sh
# Snapshot once before storage preparation and Android's boot completion.
umask 077
key_state=${A36_BOOT_KEY_STATE:-/dev/.andr36oid-subsystem-start}
key_helper=${A36_KEYHELD:-/system/bin/andr36oid-keyheld}
# Retain the claim even on failure: never turn a late press into a boot choice.
mkdir "$key_state.lock" 2>/dev/null || exit 0
IFS= read -r key_boot < /proc/sys/kernel/random/boot_id || exit 0
key_uptime=?
IFS=' ' read -r key_uptime key_idle < /proc/uptime || :
key_held=0
if "$key_helper"; then key_held=1; fi
umask 177
key_tmp=$key_state.lock/snapshot
echo "format=1
boot=$key_boot
uptime=$key_uptime
held=$key_held" > "$key_tmp" &&
    mv -f "$key_tmp" "$key_state" || exit 0
echo "early START snapshot: held=$key_held uptime=$key_uptime boot=$key_boot"
