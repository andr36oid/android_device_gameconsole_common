#!/system/bin/sh
# Reads ahead, while init keeps the card idle, the files zygote's preload, system_server,
# SystemUI and Yasaburo read later in the start. They come from a boot measured on the
# R36 Ultra (2026-12-03): files mostly resident after the start, about 200 MB for 135 MB
# used. Pages land in the page cache, which Android later reads instead of the card, and
# stay reclaimable like any other cache. Missing files (another console, another build)
# are skipped; nothing waits for this.
LIST=${A36_READAHEAD_LIST:-/system/etc/andr36oid-readahead.list}
set --
while IFS= read -r f; do
	[ -f "$f" ] && set -- "$@" "$f"
done <"$LIST"
# Yasaburo's own compiled code, wherever the package manager put the updated app.
APPS=${A36_READAHEAD_APPS:-/data/app}
for f in "$APPS"/*/org.andr36oid.yasaburo-*/oat/arm64/base.* "$APPS"/*/org.andr36oid.yasaburo-*/base.apk; do
	[ -f "$f" ] && set -- "$@" "$f"
done
[ "$#" -gt 0 ] && cat "$@" >/dev/null 2>&1
exit 0
