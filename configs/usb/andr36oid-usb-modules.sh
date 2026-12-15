#!/system/bin/sh
# Read-only, per-kernel dependency order. Built-in drivers need no entry.
# Each insmod and the owning init service have hard bounds. This service runs
# alongside boot; it never owns the display/framework admission gate.
while IFS= read -r module; do
    case "$module" in
        ''|'#'*) continue ;;
        *[!a-zA-Z0-9_.-]*|.*|*/*) continue ;;
        *.ko) ;;
        *) continue ;;
    esac
    file=/vendor/lib/modules/$module
    [ -f "$file" ] || continue
    name=${module%.ko}
    name=$(printf '%s' "$name" | tr '-' '_')
    grep -q "^$name " /proc/modules && continue
    if ! /system/bin/timeout -k 1 2 /system/bin/insmod "$file"; then
        # Another loader can win between the check and insmod.
        grep -q "^$name " /proc/modules ||
            log -t andr36oid-usb "could not load $module (failed or exceeded 2 seconds)"
    fi
done < /vendor/etc/andr36oid-usb-modules.txt
