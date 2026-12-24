#!/usr/bin/env bash
#
# Builds the libretro cores listed in emulators/cores.lock from their pinned
# commits and packs them into emulators/libretro/cores-<tier>.tar.gz together
# with a NOTICE file per tier.
#
# Building from pinned sources (instead of grabbing buildbot nightlies) is what
# lets us point at the exact corresponding source for every binary we ship.
#
# usage: build-cores.sh [--tier foss|noncommercial|all] [--ndk DIR] [--work DIR] [--jobs N] [--sources DIR] [--rebuild]
#
#   --ndk      NDK to use. Defaults to $ANDROID_NDK_HOME, otherwise the pinned
#              r27c gets downloaded into the work dir.
#   --sources  also drop a source tarball per core into DIR (optional, the NOTICE points at the sources)
#   --rebuild  build every core. Without it, a core whose commit is unchanged is
#              taken from the current archive (its sha256 is checked against the
#              NOTICE), so adding a core doesn't change the binaries of the others.
#
# Every core is checked before it gets packed: ELF for AArch64, and no ARMv8.1+
# instructions (LSE atomics etc.; the Cortex-A35 is ARMv8.0), see check-armv80.py.
# The sha256 of every core goes into the NOTICE and into libretro/cores.sha256.

set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
LOCK=$HERE/cores.lock
OUT=$HERE/libretro

NDK_URL=https://dl.google.com/android/repository/android-ndk-r27c-linux.zip
NDK_SHA256=59c2f6dc96743b5daf5d1626684640b20a6bd2b1d85b13156b90333741bad5cc
API_LEVEL=21
ABI=arm64-v8a

TIER=all
NDK=${ANDROID_NDK_HOME:-}
WORK=${TMPDIR:-/tmp}/gameconsole-cores
JOBS=$(nproc)
SOURCES=
REBUILD=

while [ $# -gt 0 ]; do
	case $1 in
		--tier) TIER=$2; shift 2 ;;
		--ndk) NDK=$2; shift 2 ;;
		--work) WORK=$2; shift 2 ;;
		--jobs) JOBS=$2; shift 2 ;;
		--sources) SOURCES=$2; shift 2 ;;
		--rebuild) REBUILD=1; shift ;;
		-h|--help) sed -n '2,24p' "$0"; exit 0 ;;
		*) echo "unknown option: $1" >&2; exit 1 ;;
	esac
done

case $TIER in foss|noncommercial|all) ;; *) echo "bad --tier: $TIER" >&2; exit 1 ;; esac

die() { echo "error: $*" >&2; exit 1; }
for t in git make cmake unzip tar gzip sha256sum; do
	command -v $t >/dev/null || die "$t not found"
done

mkdir -p "$WORK" "$OUT"
[ -n "$SOURCES" ] && mkdir -p "$SOURCES" && SOURCES=$(cd "$SOURCES" && pwd)

if [ -z "$NDK" ]; then
	NDK=$WORK/android-ndk-r27c
	if [ ! -x "$NDK/ndk-build" ]; then
		echo ">> fetching NDK r27c"
		curl -fL -o "$WORK/ndk.zip" "$NDK_URL"
		echo "$NDK_SHA256  $WORK/ndk.zip" | sha256sum -c - >/dev/null || die "NDK checksum mismatch"
		unzip -q -o "$WORK/ndk.zip" -d "$WORK"
		rm -f "$WORK/ndk.zip"
	fi
fi
[ -x "$NDK/ndk-build" ] || die "no usable NDK at $NDK"
STRIP=$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip
READELF=$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-readelf
export OBJDUMP=$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-objdump
# A retry need not disassemble identical bytes again. Invalidate successful
# checks whenever the checker or disassembler changes; failures are never cached.
VERIFY_KEY=$(cat "$HERE/scripts/check-armv80.py" "$OBJDUMP" | sha256sum | cut -d' ' -f1)
mkdir -p "$WORK/verified/$VERIFY_KEY"

# checkout <dir> <repo> <commit>
checkout() {
	local dir=$1 repo=$2 commit=$3
	if [ "$(git -C "$dir" rev-parse HEAD 2>/dev/null)" != "$commit" ]; then
		rm -rf "$dir"
		git init -q "$dir"
		git -C "$dir" remote add origin "$repo"
		git -C "$dir" fetch -q --depth 1 origin "$commit"
		git -C "$dir" checkout -q FETCH_HEAD
	fi
	# some trees have gitlinks without a .gitmodules (mupen64plus-libretro-nx)
	[ -f "$dir/.gitmodules" ] || return 0
	git -C "$dir" submodule update -q --init --recursive --depth 1
}

# build <name> <build> <path> <args> ; leaves $WORK/out/<name>_libretro_android.so
build() {
	local name=$1 kind=$2 path=$3 args=$4 src=$WORK/src/$1
	local lib=$WORK/out/${name}_libretro_android.so
	# __DATE__/__TIME__ (pcsx_rearmed prints them) follow the source commit,
	# so a rebuild of the same commit gives the same bytes
	local SOURCE_DATE_EPOCH
	SOURCE_DATE_EPOCH=$(git -C "$src" log -1 --format=%ct)
	export SOURCE_DATE_EPOCH
	case $kind in
	jni)
		# args: extra make variables, comma separated (GLES3=1,...)
		local vars=() libs
		if [ "$name" = nestopia ]; then
			# Preserve the checkout for later builds and source archives.
			# Android.mk reads the revision from the original checkout.
			local tree
			tree=$(mktemp -d "$WORK/build/nestopia.XXXXXXXX") || return 1
			tar -C "$src" --exclude=libretro/obj --exclude=libretro/libs -cf - source libretro intl palettes |
				tar -C "$tree" -xf - || return 1
			patch --batch --fuzz=0 -p1 -d "$tree" < "$HERE/scripts/cores/nestopia-ppu-bus.patch" || return 1
			local -x GIT_DIR
			GIT_DIR=$(realpath "$src/.git") || return 1
			src=$tree
		fi
		[ "$args" != "-" ] && IFS=, read -r -a vars <<<"$args"
		"$NDK/ndk-build" --no-print-directory -j"$JOBS" -C "$src/$path/jni" \
			APP_ABI=$ABI APP_PLATFORM=android-$API_LEVEL APP_STL=c++_static "${vars[@]}" >"$WORK/log/$name.log" 2>&1 || return 1
		# the module is usually "retro"; a few cores name it after themselves
		libs=$(find "$src/$path/libs/$ABI" -name '*.so' ! -name 'libc++_shared.so')
		[ "$(echo "$libs" | wc -l)" = 1 ] || die "$name: expected one library, got: $libs"
		cp "$libs" "$lib" || return 1
		;;
	script)
		# scripts/cores/<name>.sh <source dir> <output .so>
		NDK=$NDK JOBS=$JOBS "$HERE/scripts/cores/$name.sh" "$src/$path" "$lib" >"$WORK/log/$name.log" 2>&1 || return 1
		;;
	cmake)
		local b=$WORK/build/$name extra=()
		[ "$args" != "-" ] && IFS=, read -r -a extra <<<"$args"
		cmake -DCMAKE_BUILD_TYPE=Release "${extra[@]}" \
			-DANDROID_PLATFORM=android-$API_LEVEL -DANDROID_STL=c++_static -DANDROID_ABI=$ABI \
			-DCMAKE_C_FLAGS='-march=armv8-a -mtune=cortex-a35 -mno-outline-atomics' \
			-DCMAKE_CXX_FLAGS='-march=armv8-a -mtune=cortex-a35 -mno-outline-atomics' \
			-DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" \
			-S "$src/$path" -B "$b" >"$WORK/log/$name.log" 2>&1 || return 1
		cmake --build "$b" --target "${name}_libretro" -j "$JOBS" >>"$WORK/log/$name.log" 2>&1 || return 1
		local so
		so=$(find "$b" -name "${name}_libretro_android.so" -o -name "${name}_libretro.so" | head -n1)
		[ -n "$so" ] || die "$name: cmake produced no library"
		cp "$so" "$lib" || return 1
		;;
	*) die "$name: unknown build type $kind" ;;
	esac
	"$STRIP" "$lib"
}

# verify <lib> ; AArch64 ELF that runs on ARMv8.0
verify() {
	case $("$READELF" -h "$1") in *Machine:*AArch64*) ;; *) die "${1##*/}: not an AArch64 ELF" ;; esac
	local hash
	hash=$(sha256sum "$1" | cut -d' ' -f1)
	if [ -f "$WORK/verified/$VERIFY_KEY/$hash" ]; then
		echo "   ARMv8.0 check cached for sha256 $hash"
		return 0
	fi
	"$HERE/scripts/check-armv80.py" "$1" || die "${1##*/}: uses instructions the Cortex-A35 lacks"
	touch "$WORK/verified/$VERIFY_KEY/$hash"
}

# Include the build inputs of cores whose recipe applies patches to the source lock.
recipe_hash() {
	case $1 in
	azahar)
		local dir=$HERE/scripts/cores
		cat "$dir/azahar.sh" "$dir/azahar-andr36oid.patch" "$dir/azahar-a36-options.patch" "$dir/azahar-a36-audio.patch" "$dir/azahar-a36-gpu.patch" "$dir/azahar-a36-pipe.patch" "$dir/azahar-a36-pipe2.patch" "$dir/azahar-a36-speed.patch" "$dir/azahar-a36-layout.patch" "$dir/azahar-a36-mouse.patch" "$dir/azahar-a36-graphics-api.patch" "$dir/azahar-a36-sticks.patch" "$dir/azahar.profdata.xz" |
			sha256sum | cut -d' ' -f1
		;;
	nestopia)
		sha256sum "$HERE/scripts/cores/nestopia-ppu-bus.patch" | cut -d' ' -f1
		;;
	melondsds)
		local dir=$HERE/scripts/cores
		cat "$dir/melondsds.sh" "$dir/melondsds-dependencies.txt" "$dir/melondsds-api21.patch" "$dir/melondsds-tile-rows.patch" "$dir/melondsds.profdata.xz" |
			sha256sum | cut -d' ' -f1
		;;
	esac
}

# reuse <name> <tier> <commit> ; takes the core from the current archive if it
# was built from the same commit (checked against the sha256 in the NOTICE)
reuse() {
	local name=$1 tier=$2 commit=$3 so=${1}_libretro_android.so want
	[ -z "$REBUILD" ] && [ -f "$OUT/cores-$tier.tar.gz" ] && [ -f "$OUT/NOTICE-$tier.txt" ] || return 1
	want=$(awk -v n="$name" -v c="$commit" -v recipe="$(recipe_hash "$name")" '
		$1 == n && $2 ~ /^\(/ { hit = 1; next }
		hit && $1 == "commit:" { ok = ($2 == c) }
		hit && $1 == "recipe-sha256:" { current = $2 }
		hit && $1 == "sha256:" { if (ok && (!recipe || current == recipe)) print $2; exit }' "$OUT/NOTICE-$tier.txt")
	[ -n "$want" ] || return 1
	if [ -f "$WORK/out/$so" ] && [ "$(sha256sum "$WORK/out/$so" | cut -d' ' -f1)" = "$want" ]; then
		return 0
	fi
	tar -xzf "$OUT/cores-$tier.tar.gz" -O "./cores/$so" >"$WORK/out/$so" 2>/dev/null || return 1
	[ "$(sha256sum "$WORK/out/$so" | cut -d' ' -f1)" = "$want" ]
}

mkdir -p "$WORK/src" "$WORK/out" "$WORK/log" "$WORK/build"

declare -A TIER_CORES
while read -r name tier spdx kind path licfile args repo commit; do
	case $name in ''|\#*) continue ;; esac
	[ "$TIER" = all ] || [ "$TIER" = "$tier" ] || continue

	echo ">> $name ($tier, ${commit:0:7})"
	checkout "$WORK/src/$name" "$repo" "$commit"
	if reuse "$name" "$tier" "$commit"; then
		echo "   unchanged, taken from cores-$tier.tar.gz"
	else
		build "$name" "$kind" "$path" "$args" || die "$name: build failed, see $WORK/log/$name.log"
	fi
	verify "$WORK/out/${name}_libretro_android.so"
	TIER_CORES[$tier]+="$name "

	if [ -n "$SOURCES" ]; then
		# tracked files only (incl. submodules), no build leftovers
		git -C "$WORK/src/$name" ls-files --recurse-submodules | sed "s|^|$name/|" |
			tar --sort=name --owner=0 --group=0 --numeric-owner --mtime=@0 --no-recursion \
				-C "$WORK/src" -cf - -T - | gzip -9n >"$SOURCES/${name}-${commit}.tar.gz"
	fi
done <"$LOCK"

# notice <tier> <cores...>
notice() {
	local tier=$1; shift
	echo "libretro cores shipped in /system/etc/gameconsole/libretro/cores-$tier.tar.gz"
	echo "Built for $ABI (API $API_LEVEL) with Android NDK r27c from the exact commits below."
	echo "Corresponding source: the listed repository at the listed commit (including"
	echo "git submodules)."
	[ "$tier" = noncommercial ] && {
		echo
		echo "NOTE: the cores in this archive are licensed for NON-COMMERCIAL use only."
		echo "Do not sell devices or images that contain them."
	}
	local c name t spdx kind path licfile args repo commit
	for c in "$@"; do
		read -r name t spdx kind path licfile args repo commit < <(awk -v n="$c" '$1==n' "$LOCK")
		echo
		echo "================================================================================"
		echo "$name  ($spdx)"
		echo "source: $repo"
		echo "commit: $commit"
		local recipe
		recipe=$(recipe_hash "$name")
		[ -z "$recipe" ] || echo "recipe-sha256: $recipe"
		echo "sha256: $(sha256sum "$WORK/out/${name}_libretro_android.so" | cut -d' ' -f1)"
		echo "================================================================================"
		local extra_notice=$HERE/scripts/cores/$name.notice
		if [ -f "$extra_notice" ]; then
			cat "$extra_notice"
			echo
		fi
		# license: one file or several, comma separated
		local lf
		for lf in ${licfile//,/ }; do
			tr -d '\r' <"$WORK/src/$name/$lf"
		done
		# Retain dependency/component notices as well as the manifest's required
		# license inputs. In particular the SDL, wasm3, FM sound and ROM notices
		# must not disappear behind a top-level GPL/MIT/BSD label. Submodules are
		# already checked out at their gitlinks. This does not infer permissions.
		while IFS= read -r -d '' lf; do
			local rel=${lf#"$WORK/src/$name/"}
			case ,$licfile, in *,$rel,*) continue ;; esac
			printf '\n--- %s ---\n' "$rel"
			tr -d '\r' <"$lf"
		done < <(find "$WORK/src/$name" -type d -name .git -prune -o -type f \
			\( -iname 'license*' -o -iname 'licence*' -o -iname 'copying*' \
			-o -iname 'copyright*' \) -print0 | LC_ALL=C sort -z)
	done
}

for tier in "${!TIER_CORES[@]}"; do
	read -r -a cores <<<"${TIER_CORES[$tier]}"
	stage=$WORK/stage-$tier
	rm -rf "$stage"; mkdir -p "$stage/cores"
	for c in "${cores[@]}"; do
		cp "$WORK/out/${c}_libretro_android.so" "$stage/cores/"
		# scripts/cores/<name>.assets: "<folder in the core's source> <folder name next to the cores>",
		# files the core reads at run time; the setup service puts the folder next to the cores
		if [ -f "$HERE/scripts/cores/$c.assets" ]; then
			read -r from to <"$HERE/scripts/cores/$c.assets"
			cp -r "$WORK/src/$c/$from" "$stage/cores/$to" || die "$c: assets $from missing"
		fi
		# scripts/cores/<name>.info: RetroArch's core info for a core RetroArch ships none for (its name,
		# systems, file types); the setup service puts it into RetroArch's info folder
		if [ -f "$HERE/scripts/cores/$c.info" ]; then
			mkdir -p "$stage/info"
			cp "$HERE/scripts/cores/$c.info" "$stage/info/${c}_libretro.info"
		fi
	done
	notice "$tier" "${cores[@]}" >"$OUT/NOTICE-$tier.txt"
	cp "$OUT/NOTICE-$tier.txt" "$stage/NOTICE.txt"
	# plain ustar, so toybox tar on the device has nothing to trip over
	tar --format=ustar --sort=name --owner=0 --group=0 --numeric-owner --mtime=@0 -C "$stage" -cf - . \
		| gzip -9n >"$OUT/cores-$tier.tar.gz"
	echo ">> $OUT/cores-$tier.tar.gz ($(du -h "$OUT/cores-$tier.tar.gz" | cut -f1), ${#cores[@]} cores)"
done

# pinned checksums of everything in the archives, one line per core:
# <sha256>  <tier>/<file>  <size in bytes>
for tier in foss noncommercial; do
	[ -f "$OUT/cores-$tier.tar.gz" ] || continue
	rm -rf "$WORK/sum"; mkdir -p "$WORK/sum"
	tar -xzf "$OUT/cores-$tier.tar.gz" -C "$WORK/sum" ./cores
	for so in "$WORK"/sum/cores/*.so; do
		echo "$(sha256sum "$so" | cut -d' ' -f1)  $tier/${so##*/}  $(stat -c %s "$so")"
	done
done >"$OUT/cores.sha256"

