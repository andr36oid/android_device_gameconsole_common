#!/bin/bash
set -euo pipefail

# The unified release includes all pinned submodules and version metadata. andr36oid's changes
# are patches (azahar-andr36oid.patch, based on the community nano patches, and the azahar-a36
# ones below): faster on the RK3326 in real games, no long freezes while shaders build. Built with
# a clang profile from real play on an RK3326 console (azahar.profdata.xz) and ThinLTO.
version=2127.0.1
source_sha256=303304254e3847821017fd091a5e3cbfd754727b6efac1f4ed2a9f3ef34eb881
upstream=$1
output=$2
here=$(cd "$(dirname "$0")" && pwd)
# The profile is in the format of NDK r28's clang; older ones can't read it
case $(grep -s Pkg.Revision "$NDK/source.properties") in
    *"= 28."*) ;;
    *) echo "azahar: needs NDK r28 (its clang profile), got $NDK; build-cores.sh --ndk <r28>" >&2; exit 1 ;;
esac
work=$(cd "$(dirname "$output")/.." && pwd)/build/azahar
archive="$work/azahar-unified-source-$version.tar.xz"

fetch_verified() {
    local url=$1 path=$2 digest=$3
    if ! printf '%s  %s\n' "$digest" "$path" | sha256sum --check --status 2>/dev/null; then
        curl -fLsS --retry 3 "$url" -o "$path.download"
        printf '%s  %s\n' "$digest" "$path.download" | sha256sum --check
        mv "$path.download" "$path"
    fi
}

test -s "$upstream/license.txt"
mkdir -p "$work"
fetch_verified "https://github.com/azahar-emu/azahar/releases/download/$version/${archive##*/}" \
    "$archive" "$source_sha256"

# A fresh source directory avoids reapplying patches on a retry.
build=$(mktemp -d "$work/run.XXXXXX")
mkdir -p "$build/source"
tar -xJf "$archive" --strip-components=1 -C "$build/source"
patch --batch --forward --no-backup-if-mismatch -d "$build/source" -p1 -i "$here/azahar-andr36oid.patch" >/dev/null
# Settings for the core options menu (all off unless verified faster or safer in play),
# a guest RAM trim after a state load (on: about 220 MB back on a 1 GB console) and the
# perf log behind its own option.
patch --batch --forward --no-backup-if-mismatch -d "$build/source" -p1 -i "$here/azahar-a36-options.patch" >/dev/null
# Faster HLE audio, bit-exact (a flat sample buffer instead of a deque, tighter ADPCM and resampler
# loops, silent sources skipped, NEON downmix) and the swap trace only with the perf log.
patch --batch --forward --no-backup-if-mismatch -d "$build/source" -p1 -i "$here/azahar-a36-audio.patch" >/dev/null
# The right-eye skip also knows padded top-screen transfers (256x416: Mario Kart 7 drew both eyes).
patch --batch --forward --no-backup-if-mismatch -d "$build/source" -p1 -i "$here/azahar-a36-gpu.patch" >/dev/null
# Frame slots follow RetroArch's swapchain (images + 2): with 4 images the 4 fixed slots ran out every
# fourth frame, which then drained the GPU queue and emulated on RetroArch's thread (debug.a36.pipe=0: old way).
patch --batch --forward --no-backup-if-mismatch -d "$build/source" -p1 -i "$here/azahar-a36-pipe.patch" >/dev/null
# A job cut off by the 32 ms slice without a frame starts the next one at once instead of leaving the
# emulation thread idle until RetroArch finishes the frame on its own thread (debug.a36.pipe2=0: old way).
patch --batch --forward --no-backup-if-mismatch -d "$build/source" -p1 -i "$here/azahar-a36-pipe2.patch" >/dev/null
# Depth from the rasterizer where the game's depth range allows it (early depth test), emulation one
# frame ahead of RetroArch, a longer wait before a picture is repeated, valid SPIR-V (A Link Between
# Worlds crashed in Mali's shader compiler) and automatic frame skipping (core option, on).
patch --batch --forward --no-backup-if-mismatch -d "$build/source" -p1 -i "$here/azahar-a36-speed.patch" >/dev/null
# L3 + R1 switches the screen layout in a game (the layout that ships since rc3, 2026-12-10).
patch --batch --forward --no-backup-if-mismatch -d "$build/source" -p1 -i "$here/azahar-a36-layout.patch" >/dev/null
# Android captures joyMouse as a relative mouse. Feed its motion to the lower-screen stylus.
patch --batch --forward --no-backup-if-mismatch -d "$build/source" -p1 -i "$here/azahar-a36-mouse.patch" >/dev/null
# Offer only compiled renderers. Treat an old Software setting as Auto on Android.
patch --batch --forward --no-backup-if-mismatch -d "$build/source" -p1 -i "$here/azahar-a36-graphics-api.patch" >/dev/null
# Keep the joyMouse activation chord out of the game.
patch --batch --forward --no-backup-if-mismatch -d "$build/source" -p1 -i "$here/azahar-a36-sticks.patch" >/dev/null
xz -dc "$here/azahar.profdata.xz" > "$build/azahar.profdata"

flags='-march=armv8-a -mtune=cortex-a35 -mno-outline-atomics -O3 -flto=thin -mllvm -static-func-full-module-prefix=false'
flags="$flags -fprofile-use=$build/azahar.profdata -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date -Wno-backend-plugin"
cmake -S "$build/source" -B "$build/cmake" -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" \
    -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM=android-21 -DANDROID_STL=c++_static \
    "-DCMAKE_C_FLAGS=$flags" "-DCMAKE_CXX_FLAGS=$flags" \
    -DENABLE_LIBRETRO=ON -DENABLE_OPENGL=ON -DENABLE_VULKAN=ON -DENABLE_LTO=OFF "-DCMAKE_SHARED_LINKER_FLAGS=-flto=thin -Wl,--thinlto-jobs=${JOBS:-$(nproc)} -O3" \
    -DENABLE_BUILTIN_KEYBLOB=OFF -DCITRA_WARNINGS_AS_ERRORS=OFF -DGIT_EXECUTABLE=/bin/false
cmake --build "$build/cmake" --target citra_libretro -j "${JOBS:-$(nproc)}"
"$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip" -o "$output" \
    "$build/cmake/bin/Release/azahar_libretro.so"
