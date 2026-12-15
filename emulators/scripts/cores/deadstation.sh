#!/usr/bin/env bash
# Deadstation libretro core ("Deadstation (experimental)", PSP), Vulkan only, from our fork of
# tyrannotorus/emulator-deadstation-portable, branch andr36oid (libretro/ restored from PPSSPP v1.20.4).
# Recipe for scripts/cores/ (build-cores.sh "script" kind): deadstation.sh <source dir> <output .so>
#
# FFmpeg: PPSSPP's prebuilt static libraries from the ffmpeg submodule (hrydgard/ppsspp-ffmpeg, the commit
# PPSSPP v1.20.4 pins, android/arm64), as upstream PPSSPP's own libretro build uses them. The Brick build compiles the
# same submodule from source instead (shell/brick/ffmpeg.sh); not needed here. The ui submodule (the Brick's menu) is
# not used by the libretro core.
#
# API 21 like the other script and cmake cores; the A35 flags as in build-cores.sh (no LSE atomics, no outline atomics).
# Only retro_* is exported (libretro/link.T).
#
# Deadstation's assets (the fork's core/assets/, about 9.6 MB: compat.ini, knownfuncs.ini, langregion.ini,
# ppge_atlas.zim/.meta, flash0/font/*.pgf, lang/en_US.ini, vfpu/*.dat) go into the cores package as cores/deadstation/
# (deadstation.assets), and the setup service puts them next to the core. The core looks in
# <RetroArch system directory>/Deadstation/, <core assets directory>/Deadstation/ and that deadstation/ folder, in that
# order; the first that has compat.ini wins. Without them games still boot, but the VFPU tables, system fonts and
# per-game fixes are missing ("assets missing" notice). Saves and caches go to <saves>/Deadstation/.
set -euo pipefail
src=$(cd "$1" && pwd)
out=$(realpath -m "$2")
: "${NDK:?}" "${JOBS:=4}"
b=$src/.build-android
flags='-march=armv8-a -mtune=cortex-a35 -mno-outline-atomics'

ffmpeg=$src/ffmpeg/android/arm64
if [ ! -f "$ffmpeg/lib/libavcodec.a" ]; then
	git -C "$src" submodule update -q --init --depth 1 ffmpeg
fi
[ -f "$ffmpeg/lib/libavcodec.a" ] || { echo "deadstation: no prebuilt FFmpeg at $ffmpeg" >&2; exit 1; }

cmake -S "$src" -B "$b" -DCMAKE_BUILD_TYPE=Release \
	-DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" \
	-DANDROID_PLATFORM=android-21 -DANDROID_ABI=arm64-v8a -DANDROID_STL=c++_static \
	-DCMAKE_C_FLAGS="$flags" -DCMAKE_CXX_FLAGS="$flags" \
	-DLIBRETRO=ON -DDEADSTATION_FFMPEG="$ffmpeg"
cmake --build "$b" --target deadstation_libretro -j "$JOBS"
so=$b/libretro/deadstation_libretro_android.so
[ -f "$so" ]
cp "$so" "$out"
